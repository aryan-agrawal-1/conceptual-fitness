from __future__ import annotations

from collections import Counter, defaultdict
from collections.abc import Callable, Iterable
from datetime import date, timedelta
from functools import wraps
from operator import attrgetter
from typing import Any

from sqlalchemy import Select, and_, func, inspect, literal, or_, select, union_all
from sqlalchemy.orm import Session, join, load_only
from sqlalchemy.orm.attributes import InstrumentedAttribute, flag_modified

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
    UserProfile,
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
SourceKey = tuple[str, str | None, Any]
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
    def __init__(self, session: Session, profile: UserProfile, start: date) -> None:
        self.session = session
        self.profile = profile
        self.user_id = profile.user_id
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
        self.sleep_zones: dict[str, tuple[str | None, str | None]] = {}
        self.metric_sources: dict[SourceKey, Counter[str]] = {}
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

    def between(self, column: InstrumentedAttribute, start: date, end: date) -> tuple[Any, ...]:
        return column.class_.user_id == self.user_id, column >= start, column <= end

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
            ).where(*self.between(DailySummary.summary_date, start, end))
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
            select(DailyContext).where(*self.between(DailyContext.context_date, start, end))
        )
        append_by("context_date", contexts, self.contexts)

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
            select(SleepSession).where(*self.between(SleepSession.civil_date, start, end))
        ).all()
        self.add_sleeps(sleeps)
        record_ids = [sleep.raw_record_id for sleep in sleeps if sleep.raw_record_id]
        sources = self.session.execute(
            select(
                RawHealthRecord.id,
                RawHealthRecord.connection_id,
                RawHealthRecord.source_platform,
                RawHealthRecord.source_device,
                RawHealthRecord.raw_json["sleep"]["interval"]["endUtcOffset"].as_string(),
                RawHealthRecord.raw_json["metadata"]["HKTimeZone"].as_string(),
            ).where(RawHealthRecord.id.in_(record_ids))
        )
        for record_id, connection_id, platform, device, *zone in sources:
            self.record_sources[record_id] = (connection_id, platform, device)
            self.sleep_zones[record_id] = tuple(zone)

    def add_sleeps(self, sleeps: Iterable[Any]) -> None:
        append_by("civil_date", sleeps, self.sleeps)
        self.first_sleep_day = min(self.sleeps, default=None)

    def load_metric_sources(self, start: date, end: date) -> None:
        sources, tied = self.counted_sources_by(
            MetricSample.civil_date,
            MetricSample,
            MetricSample.metric.in_(SOURCED_METRICS),
            *self.between(MetricSample.civil_date, start, end),
        )
        if tied:
            rows = self.session.execute(
                samples_in_stored_order(MetricSample.civil_date).where(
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
        samples_during_sleep = join(
            SleepSession,
            MetricSample,
            and_(
                MetricSample.user_id == self.user_id,
                MetricSample.metric == HRV_METRIC,
                MetricSample.measurement_type == SDNN,
                MetricSample.observed_at >= SleepSession.start_time,
                MetricSample.observed_at <= SleepSession.end_time,
            ),
        )
        sources, tied = self.counted_sources_by(
            SleepSession.id,
            samples_during_sleep,
            *self.between(SleepSession.civil_date, start, end),
        )
        if tied:
            samples = samples_in_stored_order(SleepSession.id).select_from(samples_during_sleep)
            rows = self.session.execute(
                union_all(*(samples.where(SleepSession.id == sleep_id) for _, _, sleep_id in tied))
            )
            sources.update(counted_sources(rows))
        self.sleep_sdnn_sources.update(
            (sleep_id, counts) for (_, _, sleep_id), counts in sources.items()
        )

    def counted_sources_by(
        self,
        key: InstrumentedAttribute,
        samples: Any,
        *conditions: Any,
    ) -> tuple[dict[SourceKey, Counter[str]], list[SourceKey]]:
        group = (MetricSample.metric, MetricSample.measurement_type, key, *SOURCE_COLUMNS)
        rows = self.session.execute(
            select(*group, func.count())
            .select_from(samples)
            .outerjoin(RawHealthRecord, MetricSample.raw_record_id == RawHealthRecord.id)
            .where(*conditions)
            .group_by(*group)
        )
        sources = counted_sources(rows)
        return sources, [source for source, counts in sources.items() if is_tied(counts)]

    def load_skin_temperatures(self, start: date, end: date) -> None:
        in_range = (
            MetricSample.metric == SKIN_TEMPERATURE,
            *self.between(MetricSample.civil_date, start, end),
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
        self.average_skin_temperatures.update(tuple(row) for row in averages)

    def load_strain_history(self, history_start: date, start: date, end: date) -> None:
        rows = self.session.execute(
            select(
                DailyScore.score_date,
                DailyScore.value,
                DailyScore.status,
                DailyScore.data_quality,
                DailyScore.components,
            ).where(
                *self.between(DailyScore.score_date, history_start, end + WEEK_REMAINDER),
                DailyScore.score_type == "strain",
                DailyScore.algorithm_version == STRAIN_LOAD_VERSION,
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
                *self.between(
                    DailyBaseline.baseline_date, before - RECENT_BASELINE_WINDOW, before - ONE_DAY
                ),
                DailyBaseline.algorithm_version == BASELINE_VERSION,
            )
        )
        self.baselines.update(((row.baseline_date, row.metric), row) for row in rows)

    def load_results(self, start: date, end: date) -> None:
        scores = self.session.scalars(
            select(DailyScore).where(
                *self.between(DailyScore.score_date, start, end),
                DailyScore.algorithm_version.in_(SCORE_VERSIONS.values()),
            )
        )
        self.scores.update(((score.score_date, score.score_type), score) for score in scores)
        baselines = self.session.scalars(
            select(DailyBaseline).where(
                *self.between(DailyBaseline.baseline_date, start, end),
                DailyBaseline.algorithm_version == BASELINE_VERSION,
            )
        )
        self.baselines.update(((item.baseline_date, item.metric), item) for item in baselines)
        targets = self.session.scalars(
            select(StrainTarget).where(
                *self.between(StrainTarget.week_start_date, local_week_start(start), end),
                StrainTarget.algorithm_version == STRAIN_LOAD_VERSION,
            )
        )
        self.strain_targets.update((target.week_start_date, target) for target in targets)

    def load_activity(self, start: date, end: date) -> None:
        rollups = (
            *self.between(MetricMinuteRollup.civil_date, start, end),
            MetricMinuteRollup.avg_value.is_not(None),
        )
        heart_rates = self.session.execute(
            select(
                MetricMinuteRollup.civil_date,
                MetricMinuteRollup.bucket_start.label("observed_at"),
                MetricMinuteRollup.avg_value.label("value"),
            ).where(*rollups, MetricMinuteRollup.metric == "heart_rate")
        )
        append_by("civil_date", heart_rates, self.heart_rates)
        movement = self.session.execute(
            select(MetricMinuteRollup.civil_date, MetricMinuteRollup.bucket_start).where(
                *rollups,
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
            append_by("civil_date", samples, self.heart_rates)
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
                *self.between(MetricInterval.civil_date, start, end),
                MetricInterval.metric == "time_in_heart_rate_zone",
            )
        )
        append_by("civil_date", intervals, self.zone_intervals)

    def load_workouts(self, start: date, end: date) -> None:
        workouts = self.session.scalars(
            select(Workout)
            .where(
                *self.between(Workout.civil_date, start, end),
                Workout.status == "completed",
                Workout.deleted_at.is_(None),
            )
            .order_by(Workout.start_time, Workout.id)
        ).all()
        if not workouts:
            return
        append_by("civil_date", workouts, self.workouts)
        exercises = self.session.scalars(
            select(WorkoutExercise)
            .where(WorkoutExercise.workout_id.in_([workout.id for workout in workouts]))
            .order_by(WorkoutExercise.order_index)
        ).all()
        if not exercises:
            return
        append_by("workout_id", exercises, self.exercises)
        sets = self.session.scalars(
            select(WorkoutSet)
            .where(
                WorkoutSet.workout_exercise_id.in_([exercise.id for exercise in exercises]),
                WorkoutSet.status == "completed",
            )
            .order_by(WorkoutSet.order_index)
        )
        append_by("workout_exercise_id", sets, self.completed_sets)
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
        self.exercise_mechanics.update(tuple(row) for row in mechanics)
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


def append_by(attribute: str, items: Iterable[Any], target: dict[Any, list[Any]]) -> None:
    key = attrgetter(attribute)
    for item in items:
        target[key(item)].append(item)


def samples_in_stored_order(key: InstrumentedAttribute) -> Select:
    return select(
        MetricSample.metric,
        MetricSample.measurement_type,
        key,
        *ORDERED_SOURCE_COLUMNS,
        literal(1),
    )


def counted_sources(rows: Iterable[Any]) -> dict[SourceKey, Counter[str]]:
    sources: dict[SourceKey, Counter[str]] = defaultdict(Counter)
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


def cached_during_rebuild(calculate: Callable[..., Any]) -> Callable[..., Any]:
    @wraps(calculate)
    def cached(data: ScoreData, *args: Any) -> Any:
        key = (calculate, *args)
        if key not in data.cache:
            data.cache[key] = calculate(data, *args)
        return data.cache[key]

    return cached
