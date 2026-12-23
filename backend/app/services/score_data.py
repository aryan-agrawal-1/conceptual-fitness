from __future__ import annotations

from collections import Counter, defaultdict
from collections.abc import Callable, Iterable, Iterator
from contextlib import contextmanager
from datetime import date, timedelta
from functools import wraps
from typing import Any

from sqlalchemy import and_, func, inspect, literal, or_, select, union_all
from sqlalchemy.orm import Session, load_only
from sqlalchemy.orm.attributes import flag_modified

from app.models import (
    DailyBaseline,
    DailyContext,
    DailyScore,
    DailySummary,
    ExerciseCatalogItem,
    MetricInterval,
    MetricMinuteRollup,
    MetricSample,
    RawHealthRecord,
    SleepSession,
    StrainTarget,
    Workout,
    WorkoutExercise,
    WorkoutSet,
)
from app.services.health_dates import local_week_start
from app.services.hrv import HRV_METRIC, RMSSD, SDNN, hrv_source_approved


BASELINE_VERSION = "baseline_v2"
SLEEP_SCORE_VERSION = "sleep_score_v3"
READINESS_SCORE_VERSION = "readiness_score_v3"
STRAIN_LOAD_VERSION = "strain_load_v3"
SCORE_VERSIONS = {
    "sleep": SLEEP_SCORE_VERSION,
    "readiness": READINESS_SCORE_VERSION,
    "strain": STRAIN_LOAD_VERSION,
}

BASELINE_WINDOW = timedelta(days=60)
STRAIN_WINDOW = timedelta(days=90)
RECENT_BASELINE_WINDOW = timedelta(days=4)
PRIOR_SET_WINDOW = timedelta(days=90)
WEEK_REMAINDER = timedelta(days=6)
ONE_DAY = timedelta(days=1)

SKIN_TEMPERATURE = "skin_temperature_variation"
SOURCED_METRICS = (
    HRV_METRIC,
    "resting_heart_rate",
    "respiratory_rate",
    "oxygen_saturation",
    SKIN_TEMPERATURE,
)

SOURCE_COLUMNS = (
    MetricSample.source_platform,
    MetricSample.source_device,
    RawHealthRecord.connection_id,
    RawHealthRecord.source_platform,
    RawHealthRecord.source_device,
)
ORDERED_SOURCE_COLUMNS = (
    MetricSample.source_platform,
    MetricSample.source_device,
    *(
        select(column)
        .where(RawHealthRecord.id == MetricSample.raw_record_id)
        .correlate(MetricSample)
        .scalar_subquery()
        for column in SOURCE_COLUMNS[2:]
    ),
)
IDENTITY_COLUMNS = {
    "id",
    "user_id",
    "baseline_date",
    "metric",
    "score_date",
    "score_type",
    "algorithm_version",
    "created_at",
    "updated_at",
}


class ScoreData:
    def __init__(self, session: Session, user_id: str, start: date) -> None:
        self.session = session
        self.user_id = user_id
        self.start = start
        self.loaded_through = start - ONE_DAY
        self.cache: dict[tuple[Any, ...], Any] = {}
        self.summaries: dict[date, Any] = {}
        self.earlier_hrv_type: str | None = None
        self.contexts: dict[date, list[DailyContext]] = defaultdict(list)
        self.sleeps: dict[date, list[Any]] = defaultdict(list)
        self.first_sleep_day: date | None = None
        self.sleep_burden: tuple[date, float, float] | None = None
        self.record_sources: dict[str, tuple[str, str | None, str | None]] = {}
        self.metric_sources: dict[tuple[str, str | None, date], Counter[str]] = {}
        self.sleep_sdnn_sources: dict[str, Counter[str]] = {}
        self.skin_temperatures: dict[date, list[float]] = defaultdict(list)
        self.average_skin_temperatures: dict[date, float] = {}
        self.scores: dict[tuple[date, str], Any] = {}
        self.baselines: dict[tuple[date, str], Any] = {}
        self.strain_targets: dict[date, StrainTarget] = {}
        self.heart_rates: dict[date, list[Any]] = defaultdict(list)
        self.movement_minutes: dict[date, set[Any]] = defaultdict(set)
        self.zone_intervals: dict[date, list[Any]] = defaultdict(list)
        self.workouts: dict[date, list[Workout]] = defaultdict(list)
        self.exercises: dict[str, list[WorkoutExercise]] = defaultdict(list)
        self.completed_sets: dict[str, list[WorkoutSet]] = defaultdict(list)
        self.prior_sets: dict[str, list[tuple[Any, Workout]]] = defaultdict(list)
        self.exercise_mechanics: dict[str, str | None] = {}

    def load_through(self, end: date) -> None:
        start = self.loaded_through + ONE_DAY
        is_first_load = start == self.start
        history_start = start - BASELINE_WINDOW if is_first_load else start
        if is_first_load:
            self.load_earlier_hrv_type(history_start)
            self.load_earlier_sleeps(history_start)
            self.load_recent_baselines(start)
        self.load_summaries(history_start, end)
        self.load_contexts(history_start, end)
        self.load_sleeps(history_start, end)
        self.load_metric_sources(history_start, end)
        self.load_skin_temperatures(history_start, end)
        self.load_strain_history(start - STRAIN_WINDOW if is_first_load else end, start, end)
        self.load_results(start, end)
        self.load_activity(start, end)
        self.load_workouts(start, end)
        self.loaded_through = end

    def load_summaries(self, start: date, end: date) -> None:
        rows = self.session.execute(
            select(
                DailySummary.summary_date,
                DailySummary.data_quality,
                DailySummary.resting_heart_rate,
                DailySummary.heart_rate_variability,
                DailySummary.heart_rate_variability_type,
                DailySummary.hrv_rmssd,
                DailySummary.hrv_sdnn,
                DailySummary.oxygen_saturation,
                DailySummary.respiratory_rate,
            ).where(
                DailySummary.user_id == self.user_id,
                DailySummary.summary_date >= start,
                DailySummary.summary_date <= end,
            )
        )
        self.summaries.update((row.summary_date, row) for row in rows)

    def load_earlier_hrv_type(self, before: date) -> None:
        self.earlier_hrv_type = self.session.scalar(
            select(DailySummary.heart_rate_variability_type)
            .where(
                DailySummary.user_id == self.user_id,
                DailySummary.summary_date < before,
                DailySummary.heart_rate_variability_type.is_not(None),
            )
            .order_by(DailySummary.summary_date.desc())
            .limit(1)
        )

    def hrv_type_on(self, day: date) -> str:
        while day >= self.start - BASELINE_WINDOW:
            summary = self.summaries.get(day)
            if summary is not None and summary.heart_rate_variability_type is not None:
                return summary.heart_rate_variability_type or RMSSD
            day -= ONE_DAY
        return self.earlier_hrv_type or RMSSD

    def load_contexts(self, start: date, end: date) -> None:
        contexts = self.session.scalars(
            select(DailyContext).where(
                DailyContext.user_id == self.user_id,
                DailyContext.context_date >= start,
                DailyContext.context_date <= end,
            )
        )
        for context in contexts:
            self.contexts[context.context_date].append(context)

    def load_earlier_sleeps(self, before: date) -> None:
        self.add_sleeps(
            self.session.execute(
                select(
                    SleepSession.id,
                    SleepSession.civil_date,
                    SleepSession.start_time,
                    SleepSession.end_time,
                    SleepSession.minutes_asleep,
                    SleepSession.minutes_in_sleep_period,
                    SleepSession.is_main_sleep,
                ).where(SleepSession.user_id == self.user_id, SleepSession.civil_date < before)
            )
        )

    def load_sleeps(self, start: date, end: date) -> None:
        sleeps = self.session.scalars(
            select(SleepSession).where(
                SleepSession.user_id == self.user_id,
                SleepSession.civil_date >= start,
                SleepSession.civil_date <= end,
            )
        ).all()
        self.add_sleeps(sleeps)
        record_ids = [sleep.raw_record_id for sleep in sleeps if sleep.raw_record_id]
        sources = self.session.execute(
            select(
                RawHealthRecord.id,
                RawHealthRecord.connection_id,
                RawHealthRecord.source_platform,
                RawHealthRecord.source_device,
            ).where(RawHealthRecord.id.in_(record_ids))
        )
        for record_id, connection_id, platform, device in sources:
            self.record_sources[record_id] = (connection_id, platform, device)

    def add_sleeps(self, sleeps: Iterable[Any]) -> None:
        for sleep in sleeps:
            self.sleeps[sleep.civil_date].append(sleep)
        self.first_sleep_day = min((day for day, items in self.sleeps.items() if items), default=None)

    def load_metric_sources(self, start: date, end: date) -> None:
        group = (
            MetricSample.metric,
            MetricSample.measurement_type,
            MetricSample.civil_date,
            *SOURCE_COLUMNS,
        )
        rows = self.session.execute(
            select(*group, func.count())
            .outerjoin(RawHealthRecord, MetricSample.raw_record_id == RawHealthRecord.id)
            .where(
                MetricSample.user_id == self.user_id,
                MetricSample.metric.in_(SOURCED_METRICS),
                MetricSample.civil_date >= start,
                MetricSample.civil_date <= end,
            )
            .group_by(*group)
        )
        sources = counted_sources(rows)
        tied = {key for key, counts in sources.items() if is_tied(counts)}
        if tied:
            rows = self.session.execute(
                select(
                    MetricSample.metric,
                    MetricSample.measurement_type,
                    MetricSample.civil_date,
                    *ORDERED_SOURCE_COLUMNS,
                    literal(1),
                ).where(
                    MetricSample.user_id == self.user_id,
                    MetricSample.metric.in_({metric for metric, _, _ in tied}),
                    MetricSample.civil_date.in_({day for _, _, day in tied}),
                )
            )
            in_stored_order = counted_sources(rows)
            sources.update((key, in_stored_order[key]) for key in tied)
        self.metric_sources.update(sources)
        if any(
            summary.hrv_sdnn is not None
            for day, summary in self.summaries.items()
            if start <= day <= end
        ):
            self.load_sleep_sdnn_sources(start, end)

    def load_sleep_sdnn_sources(self, start: date, end: date) -> None:
        during_sleep = (
            MetricSample.user_id == self.user_id,
            MetricSample.metric == HRV_METRIC,
            MetricSample.measurement_type == SDNN,
            MetricSample.observed_at >= SleepSession.start_time,
            MetricSample.observed_at <= SleepSession.end_time,
        )
        group = (MetricSample.metric, MetricSample.measurement_type, SleepSession.id, *SOURCE_COLUMNS)
        rows = self.session.execute(
            select(*group, func.count())
            .select_from(SleepSession)
            .join(MetricSample, and_(*during_sleep))
            .outerjoin(RawHealthRecord, MetricSample.raw_record_id == RawHealthRecord.id)
            .where(
                SleepSession.user_id == self.user_id,
                SleepSession.civil_date >= start,
                SleepSession.civil_date <= end,
            )
            .group_by(*group)
        )
        sources = counted_sources(rows)
        tied = [key for key, counts in sources.items() if is_tied(counts)]
        if tied:
            rows = self.session.execute(
                union_all(
                    *(
                        select(
                            MetricSample.metric,
                            MetricSample.measurement_type,
                            SleepSession.id,
                            *ORDERED_SOURCE_COLUMNS,
                            literal(1),
                        )
                        .select_from(SleepSession)
                        .join(MetricSample, and_(*during_sleep))
                        .where(SleepSession.id == sleep_id)
                        for _, _, sleep_id in tied
                    )
                )
            )
            sources.update(counted_sources(rows))
        self.sleep_sdnn_sources.update(
            (sleep_id, counts) for (_, _, sleep_id), counts in sources.items()
        )

    def load_skin_temperatures(self, start: date, end: date) -> None:
        in_range = (
            MetricSample.user_id == self.user_id,
            MetricSample.metric == SKIN_TEMPERATURE,
            MetricSample.civil_date >= start,
            MetricSample.civil_date <= end,
        )
        for day, value in self.session.execute(
            select(MetricSample.civil_date, MetricSample.value).where(*in_range)
        ):
            self.skin_temperatures[day].append(value)
        averages = self.session.execute(
            select(MetricSample.civil_date, func.avg(MetricSample.value))
            .where(*in_range)
            .group_by(MetricSample.civil_date)
        )
        self.average_skin_temperatures.update((day, value) for day, value in averages)

    def load_strain_history(self, history_start: date, start: date, end: date) -> None:
        rows = self.session.execute(
            select(
                DailyScore.score_date,
                DailyScore.value,
                DailyScore.status,
                DailyScore.data_quality,
                DailyScore.components,
            ).where(
                DailyScore.user_id == self.user_id,
                DailyScore.score_type == "strain",
                DailyScore.algorithm_version == STRAIN_LOAD_VERSION,
                DailyScore.score_date >= history_start,
                DailyScore.score_date <= end + WEEK_REMAINDER,
                or_(DailyScore.score_date < start, DailyScore.score_date > end),
            )
        )
        self.scores.update(((row.score_date, "strain"), row) for row in rows)

    def load_recent_baselines(self, before: date) -> None:
        rows = self.session.execute(
            select(
                DailyBaseline.baseline_date,
                DailyBaseline.metric,
                DailyBaseline.valid_day_count,
                DailyBaseline.median_value,
                DailyBaseline.spread_value,
                DailyBaseline.lower_bound,
                DailyBaseline.upper_bound,
                DailyBaseline.metadata_json,
            ).where(
                DailyBaseline.user_id == self.user_id,
                DailyBaseline.algorithm_version == BASELINE_VERSION,
                DailyBaseline.baseline_date >= before - RECENT_BASELINE_WINDOW,
                DailyBaseline.baseline_date < before,
            )
        )
        self.baselines.update(((row.baseline_date, row.metric), row) for row in rows)

    def load_results(self, start: date, end: date) -> None:
        scores = self.session.scalars(
            select(DailyScore).where(
                DailyScore.user_id == self.user_id,
                DailyScore.algorithm_version.in_(SCORE_VERSIONS.values()),
                DailyScore.score_date >= start,
                DailyScore.score_date <= end,
            )
        )
        self.scores.update(((score.score_date, score.score_type), score) for score in scores)
        baselines = self.session.scalars(
            select(DailyBaseline).where(
                DailyBaseline.user_id == self.user_id,
                DailyBaseline.algorithm_version == BASELINE_VERSION,
                DailyBaseline.baseline_date >= start,
                DailyBaseline.baseline_date <= end,
            )
        )
        self.baselines.update(((item.baseline_date, item.metric), item) for item in baselines)
        targets = self.session.scalars(
            select(StrainTarget).where(
                StrainTarget.user_id == self.user_id,
                StrainTarget.algorithm_version == STRAIN_LOAD_VERSION,
                StrainTarget.week_start_date >= local_week_start(start),
                StrainTarget.week_start_date <= end,
            )
        )
        self.strain_targets.update((target.week_start_date, target) for target in targets)

    def load_activity(self, start: date, end: date) -> None:
        in_range = (
            MetricMinuteRollup.user_id == self.user_id,
            MetricMinuteRollup.civil_date >= start,
            MetricMinuteRollup.civil_date <= end,
            MetricMinuteRollup.avg_value.is_not(None),
        )
        heart_rates = self.session.execute(
            select(
                MetricMinuteRollup.civil_date,
                MetricMinuteRollup.bucket_start.label("observed_at"),
                MetricMinuteRollup.avg_value.label("value"),
            ).where(*in_range, MetricMinuteRollup.metric == "heart_rate")
        )
        for row in heart_rates:
            self.heart_rates[row[0]].append(row)
        movement = self.session.execute(
            select(MetricMinuteRollup.civil_date, MetricMinuteRollup.bucket_start).where(
                *in_range,
                MetricMinuteRollup.metric.in_(("steps", "distance")),
                MetricMinuteRollup.sum_value > 0,
            )
        )
        for day, bucket_start in movement:
            self.movement_minutes[day].add(bucket_start.replace(second=0, microsecond=0))
        days_without_rollups = [
            day
            for offset in range((end - start).days + 1)
            if (day := start + timedelta(days=offset)) not in self.heart_rates
        ]
        if days_without_rollups:
            samples = self.session.execute(
                select(MetricSample.civil_date, MetricSample.observed_at, MetricSample.value)
                .where(
                    MetricSample.user_id == self.user_id,
                    MetricSample.metric == "heart_rate",
                    MetricSample.civil_date.in_(days_without_rollups),
                )
                .order_by(MetricSample.observed_at)
            )
            for row in samples:
                self.heart_rates[row[0]].append(row)
        intervals = self.session.execute(
            select(
                MetricInterval.civil_date,
                MetricInterval.start_time,
                MetricInterval.end_time,
                MetricInterval.value,
                RawHealthRecord.raw_json,
            )
            .join(RawHealthRecord, MetricInterval.raw_record_id == RawHealthRecord.id)
            .where(
                MetricInterval.user_id == self.user_id,
                MetricInterval.metric == "time_in_heart_rate_zone",
                MetricInterval.civil_date >= start,
                MetricInterval.civil_date <= end,
            )
        )
        for row in intervals:
            self.zone_intervals[row.civil_date].append(row)

    def load_workouts(self, start: date, end: date) -> None:
        workouts = self.session.scalars(
            select(Workout)
            .where(
                Workout.user_id == self.user_id,
                Workout.civil_date >= start,
                Workout.civil_date <= end,
                Workout.status == "completed",
                Workout.deleted_at.is_(None),
            )
            .order_by(Workout.start_time)
        ).all()
        if not workouts:
            return
        for workout in workouts:
            self.workouts[workout.civil_date].append(workout)
        exercises = self.session.scalars(
            select(WorkoutExercise)
            .where(WorkoutExercise.workout_id.in_([workout.id for workout in workouts]))
            .order_by(WorkoutExercise.order_index)
        ).all()
        if not exercises:
            return
        for exercise in exercises:
            self.exercises[exercise.workout_id].append(exercise)
        sets = self.session.scalars(
            select(WorkoutSet)
            .where(
                WorkoutSet.workout_exercise_id.in_([exercise.id for exercise in exercises]),
                WorkoutSet.status == "completed",
            )
            .order_by(WorkoutSet.order_index)
        )
        for item in sets:
            self.completed_sets[item.workout_exercise_id].append(item)
        self.load_exercise_history(workouts, exercises)

    def load_exercise_history(
        self,
        workouts: list[Workout],
        exercises: list[WorkoutExercise],
    ) -> None:
        exercise_ids = {item.exercise_id for item in exercises if item.exercise_id is not None}
        names = {item.name_snapshot for item in exercises if item.exercise_id is None}
        mechanics = self.session.execute(
            select(ExerciseCatalogItem.id, ExerciseCatalogItem.mechanic).where(
                ExerciseCatalogItem.id.in_(exercise_ids)
            )
        )
        self.exercise_mechanics.update((item_id, mechanic) for item_id, mechanic in mechanics)
        in_history = (
            Workout.user_id == self.user_id,
            Workout.deleted_at.is_(None),
            Workout.status == "completed",
            Workout.start_time >= workouts[0].start_time - PRIOR_SET_WINDOW,
            Workout.start_time < workouts[-1].start_time,
        )
        prior_workouts = {
            workout.id: workout
            for workout in self.session.scalars(
                select(Workout).where(*in_history).options(load_only(Workout.start_time))
            )
        }
        prior_sets = self.session.execute(
            select(
                WorkoutExercise.workout_id,
                WorkoutExercise.exercise_id,
                WorkoutExercise.name_snapshot,
                WorkoutSet.reps,
                WorkoutSet.rir,
                WorkoutSet.load_value,
                WorkoutSet.load_unit,
                WorkoutSet.load_per_implement,
                WorkoutSet.implement_count,
                WorkoutSet.added_load_kg,
                WorkoutSet.assistance_kg,
            )
            .join(WorkoutExercise, WorkoutSet.workout_exercise_id == WorkoutExercise.id)
            .join(Workout, WorkoutExercise.workout_id == Workout.id)
            .where(
                *in_history,
                WorkoutSet.status == "completed",
                or_(
                    WorkoutExercise.exercise_id.in_(exercise_ids),
                    WorkoutExercise.name_snapshot.in_(names),
                ),
            )
        )
        history: dict[str, list[tuple[Any, Workout]]] = defaultdict(list)
        for item in prior_sets:
            for identity in {item.exercise_id, item.name_snapshot} & (exercise_ids | names):
                history[identity].append((item, prior_workouts[item.workout_id]))
        self.prior_sets.update(history)

    def write_results(self) -> None:
        for item in self.session.dirty:
            if isinstance(item, (DailyBaseline, DailyScore)) and self.session.is_modified(item):
                for attribute in inspect(item).mapper.column_attrs:
                    if attribute.key not in IDENTITY_COLUMNS:
                        flag_modified(item, attribute.key)
        self.session.flush()


def counted_sources(rows: Iterable[Any]) -> dict[tuple[str, str | None, Any], Counter[str]]:
    sources: dict[tuple[str, str | None, Any], Counter[str]] = defaultdict(Counter)
    for metric, measurement_type, key, platform, device, connection_id, *record, count in rows:
        if metric != HRV_METRIC:
            measurement_type = None
        elif not hrv_source_approved(platform):
            continue
        record_platform, record_device = record
        source = ":".join(filter(None, (platform or record_platform, device or record_device)))
        signature = f"{connection_id or 'unknown_account'}:{source or 'google_health'}"
        sources[metric, measurement_type, key][signature] += count
    return sources


def is_tied(counts: Counter[str]) -> bool:
    leaders = counts.most_common(2)
    return len(leaders) == 2 and leaders[0][1] == leaders[1][1]


@contextmanager
def loaded_score_data(session: Session, user_id: str, start: date) -> Iterator[ScoreData]:
    session.flush()
    data = ScoreData(session, user_id, start)
    session.info["score_data"] = data
    try:
        yield data
    finally:
        del session.info["score_data"]


def active_score_data(session: Session) -> ScoreData | None:
    return session.info.get("score_data")


def score_data(session: Session, user_id: str, day: date) -> ScoreData:
    data = active_score_data(session)
    if data is None:
        data = ScoreData(session, user_id, day)
        data.load_through(day)
    return data


def cached_during_rebuild(calculate: Callable[..., Any]) -> Callable[..., Any]:
    @wraps(calculate)
    def cached(session: Session, *args: Any) -> Any:
        data = session.info.get("score_data")
        if data is None:
            return calculate(session, *args)
        key = (calculate, *args)
        if key not in data.cache:
            data.cache[key] = calculate(session, *args)
        return data.cache[key]

    return cached
