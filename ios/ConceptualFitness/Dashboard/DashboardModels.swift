import Foundation

struct DashboardBundle: Decodable {
    let snapshot: DashboardSnapshot
    let metricSummaries: [String: MetricDashboardSummary]
    let recentWorkouts: [WorkoutSummary]
    let vo2Max: VO2MaxDetail?
    let connections: DashboardConnections?

    enum CodingKeys: String, CodingKey {
        case snapshot
        case metricSummaries = "metric_summaries"
        case recentWorkouts = "recent_workouts"
        case vo2Max = "vo2_max"
        case connections
    }
}

struct DashboardConnections: Decodable {
    let healthConnections: [DashboardHealthConnection]

    enum CodingKeys: String, CodingKey {
        case healthConnections = "health_connections"
    }
}

struct DashboardHealthConnection: Decodable {
    let lastSyncAt: String?

    enum CodingKeys: String, CodingKey {
        case lastSyncAt = "last_sync_at"
    }
}

struct MetricDashboardSummary: Decodable {
    let metric: String?
    let unit: String?
    let current: MetricPoint?
    let previous: MetricPoint?
    let trend: MetricTrend?
    let baseline: MetricBaseline?
    let dataQuality: String?
    let higherIsBetter: Bool?
    let weekPoints: [MiniMetricChartPoint]

    enum CodingKeys: String, CodingKey {
        case metric
        case unit
        case current
        case previous
        case trend
        case baseline
        case dataQuality = "data_quality"
        case higherIsBetter = "higher_is_better"
        case weekPoints = "week_points"
    }

    init(
        metric: String? = nil,
        unit: String? = nil,
        current: MetricPoint? = nil,
        previous: MetricPoint? = nil,
        trend: MetricTrend? = nil,
        baseline: MetricBaseline? = nil,
        dataQuality: String? = nil,
        higherIsBetter: Bool? = nil,
        weekPoints: [MiniMetricChartPoint] = []
    ) {
        self.metric = metric
        self.unit = unit
        self.current = current
        self.previous = previous
        self.trend = trend
        self.baseline = baseline
        self.dataQuality = dataQuality
        self.higherIsBetter = higherIsBetter
        self.weekPoints = weekPoints
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        metric = try container.decodeIfPresent(String.self, forKey: .metric)
        unit = try container.decodeIfPresent(String.self, forKey: .unit)
        current = try container.decodeIfPresent(MetricPoint.self, forKey: .current)
        previous = try container.decodeIfPresent(MetricPoint.self, forKey: .previous)
        trend = try container.decodeIfPresent(MetricTrend.self, forKey: .trend)
        baseline = try container.decodeIfPresent(MetricBaseline.self, forKey: .baseline)
        dataQuality = try container.decodeIfPresent(String.self, forKey: .dataQuality)
        higherIsBetter = try container.decodeIfPresent(Bool.self, forKey: .higherIsBetter)
        weekPoints = try container.decodeIfPresent([MiniMetricChartPoint].self, forKey: .weekPoints) ?? []
    }
}

struct DashboardSnapshot: Decodable {
    let userID: String
    let date: String
    let dataQuality: String?
    let metrics: DashboardMetrics?
    let scores: DashboardScores
    let strainTarget: StrainTarget?

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case date
        case dataQuality = "data_quality"
        case metrics
        case scores
        case strainTarget = "strain_target"
    }
}

struct DashboardMetrics: Decodable {
    let steps: Int?
    let activeCalories: Double?
    let totalCalories: Double?
    let distanceMeters: Double?
    let restingHeartRate: Double?
    let heartRateVariability: Double?
    let oxygenSaturation: Double?
    let respiratoryRate: Double?
    let sleepMinutes: Int?
    let workoutCount: Int?
    let dataQuality: String?

    enum CodingKeys: String, CodingKey {
        case steps
        case activeCalories = "active_calories"
        case totalCalories = "total_calories"
        case distanceMeters = "distance_meters"
        case restingHeartRate = "resting_heart_rate"
        case heartRateVariability = "heart_rate_variability"
        case oxygenSaturation = "oxygen_saturation"
        case respiratoryRate = "respiratory_rate"
        case sleepMinutes = "sleep_minutes"
        case workoutCount = "workout_count"
        case dataQuality = "data_quality"
    }
}

struct DashboardScores: Decodable {
    let sleep: DailyScore?
    let strain: DailyScore?
    let readiness: DailyScore?
}

struct DailyScore: Decodable {
    let value: Double?
    let unit: String?
    let status: String?
    let confidencePhase: String?
    let dataQuality: String?
    let components: [String: JSONValue]?
    let inputs: [String: JSONValue]?
    let reasons: [ScoreReason]?

    enum CodingKeys: String, CodingKey {
        case value
        case unit
        case status
        case confidencePhase = "confidence_phase"
        case dataQuality = "data_quality"
        case components
        case inputs
        case reasons
    }
}

struct ScoreReason: Decodable {
    let code: String?
    let severity: String?
    let message: String?
    let direction: String?
}

struct StrainTarget: Decodable {
    let targetLoadPoints: Double?
    let chronicLoadPoints: Double?
    let acuteLoadPoints: Double?
    let progressLoadPoints: Double?
    let progressRatio: Double?
    let loadBand: String?
    let confidencePhase: String?
    let components: [String: JSONValue]?
    let inputs: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case targetLoadPoints = "target_load_points"
        case chronicLoadPoints = "chronic_load_points"
        case acuteLoadPoints = "acute_load_points"
        case progressLoadPoints = "progress_load_points"
        case progressRatio = "progress_ratio"
        case loadBand = "load_band"
        case confidencePhase = "confidence_phase"
        case components
        case inputs
    }
}

enum JSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            self = .array(try container.decode([JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }
}

struct WorkoutSummary: Decodable, Identifiable {
    let id: String
    let workoutType: String?
    let startTime: String?
    let date: String?
    let durationSeconds: Int?
    let distanceMeters: Double?
    let activeCalories: Double?
    let heartRate: HeartRateSummary?
    let intensity: String?
    let strainLoadPoints: Double?
    var title: String? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case workoutType = "workout_type"
        case startTime = "start_time"
        case date
        case durationSeconds = "duration_seconds"
        case distanceMeters = "distance_meters"
        case activeCalories = "active_calories"
        case heartRate = "heart_rate"
        case intensity
        case strainLoadPoints = "strain_load_points"
    }
}

struct HeartRateSummary: Decodable {
    let averageBPM: Double?
    let minBPM: Double?
    let maxBPM: Double?
    let sampleCount: Int?

    init(averageBPM: Double?, minBPM: Double?, maxBPM: Double?, sampleCount: Int? = nil) {
        self.averageBPM = averageBPM
        self.minBPM = minBPM
        self.maxBPM = maxBPM
        self.sampleCount = sampleCount
    }

    enum CodingKeys: String, CodingKey {
        case averageBPM = "average_bpm"
        case minBPM = "min_bpm"
        case maxBPM = "max_bpm"
        case sampleCount = "sample_count"
    }
}

struct WorkoutDetail: Decodable, Identifiable {
    let id: String
    let workoutType: String?
    let startTime: String?
    let endTime: String?
    let date: String?
    let durationSeconds: Int?
    let distanceMeters: Double?
    let activeCalories: Double?
    let heartRate: HeartRateSummary?
    let heartRateZones: [WorkoutHeartRateZone]
    let zoneSource: String?
    let intensity: String?
    let strainLoadPoints: Double?
    let heartRateSamples: [WorkoutHeartRateSample]
    let sessionStructureStatus: String?
    let strengthSession: FitnessWorkout?

    enum CodingKeys: String, CodingKey {
        case id
        case workoutType = "workout_type"
        case startTime = "start_time"
        case endTime = "end_time"
        case date
        case durationSeconds = "duration_seconds"
        case distanceMeters = "distance_meters"
        case activeCalories = "active_calories"
        case heartRate = "heart_rate"
        case heartRateZones = "heart_rate_zones"
        case zoneSource = "zone_source"
        case intensity
        case strainLoadPoints = "strain_load_points"
        case heartRateSamples = "heart_rate_samples"
        case sessionStructureStatus = "session_structure_status"
        case strengthSession = "strength_session"
    }
}

struct WorkoutHeartRateZone: Decodable, Identifiable {
    let zone: String
    let seconds: Int
    let thresholds: [String: WorkoutZoneThreshold]?

    var id: String { zone }
}

struct WorkoutZoneThreshold: Decodable {
    let minBPM: Double?
    let maxBPM: Double?

    enum CodingKeys: String, CodingKey {
        case minBPM = "min_bpm"
        case maxBPM = "max_bpm"
    }
}

struct WorkoutHeartRateSample: Decodable, Identifiable {
    let observedAt: String?
    let value: Double?

    var id: String { "\(observedAt ?? "sample")-\(value?.clean ?? "--")" }

    enum CodingKeys: String, CodingKey {
        case observedAt = "observed_at"
        case value
    }
}

struct VO2MaxDetail: Decodable {
    let current: MetricPoint?
    let dataQuality: String?

    enum CodingKeys: String, CodingKey {
        case current
        case dataQuality = "data_quality"
    }
}

struct MetricPoint: Decodable {
    let value: Double?
    let date: String?
}

struct MetricTrend: Decodable {
    let direction: String?
}

struct MetricBaseline: Decodable {
    let comparison: String?
}

struct BaselineMetricDetail: Decodable {
    let current: MetricPoint?
    let trend: MetricTrend
    let summary: BaselineMetricSummary
    let chart: MetricChart<BaselineMetricChartPoint>
    let distribution: BaselineMetricDistribution
    let coverage: MetricCoverage
}

struct ActivityMetricDetail: Decodable {
    let summary: BaselineMetricSummary
    let chart: MetricChart<BaselineMetricChartPoint>
    let intraday: MetricIntraday<StepsIntradayPoint>
}

struct MetricIntraday<Point: Decodable>: Decodable {
    let available: Bool
    let retentionDays: Int?
    let points: [Point]

    enum CodingKeys: String, CodingKey {
        case available
        case retentionDays = "retention_days"
        case points
    }
}

struct StepsIntradayPoint: Decodable, Identifiable {
    let bucketStart: String?
    let value: Double?

    var id: String { "\(bucketStart ?? "hour")-\(value?.clean ?? "--")" }

    enum CodingKeys: String, CodingKey {
        case bucketStart = "bucket_start"
        case value
    }
}

struct HeartRateDetail: Decodable {
    let summary: BaselineMetricSummary
    let series: [HeartRateChartPoint]
    let intraday: MetricIntraday<HeartRateIntradayPoint>
    let drivers: HeartRateDrivers
    let zones: HeartRateZonesSummary
}

struct HeartRateChartPoint: Decodable, Identifiable {
    let date: String?
    let value: Double?
    let minValue: Double?
    let maxValue: Double?

    var id: String { date ?? "heart-rate-\(value?.clean ?? "missing")" }

    enum CodingKeys: String, CodingKey {
        case date
        case value
        case minValue = "min_value"
        case maxValue = "max_value"
    }
}

struct HeartRateIntradayPoint: Decodable, Identifiable {
    let observedAt: String?
    let value: Double?

    var id: String { "\(observedAt ?? "point")-\(value?.clean ?? "--")" }

    enum CodingKeys: String, CodingKey {
        case observedAt = "observed_at"
        case value
    }
}

struct HeartRateDrivers: Decodable {
    let sleep: HeartRateSleepDriver
    let workouts: [WorkoutSummary]
}

struct HeartRateSleepDriver: Decodable {
    let sleepMinutes: Double?
    let averageSleepMinutes: Double?
    let sleepDebtMinutes: Double?
    let latestScore: Double?
    let averageScore: Double?

    enum CodingKeys: String, CodingKey {
        case sleepMinutes = "sleep_minutes"
        case averageSleepMinutes = "average_sleep_minutes"
        case sleepDebtMinutes = "sleep_debt_minutes"
        case latestScore = "latest_score"
        case averageScore = "average_score"
    }
}

struct HeartRateZonesSummary: Decodable {
    let source: String?
    let items: [WorkoutHeartRateZone]
}

struct BaselineMetricSummary: Decodable {
    let primaryValue: Double?
    let latestValue: Double?
    let baselineLowerBound: Double?
    let baselineUpperBound: Double?
    let baselineRelation: String?
    let confidencePhase: String?
    let trend: String?
    let absoluteChange: Double?
    let validDays: Int?
    let periodDays: Int?
    let dataQuality: String?

    enum CodingKeys: String, CodingKey {
        case primaryValue = "primary_value"
        case latestValue = "latest_value"
        case baselineLowerBound = "baseline_lower_bound"
        case baselineUpperBound = "baseline_upper_bound"
        case baselineRelation = "baseline_relation"
        case confidencePhase = "confidence_phase"
        case trend
        case absoluteChange = "absolute_change"
        case validDays = "valid_days"
        case periodDays = "period_days"
        case dataQuality = "data_quality"
    }
}

struct MetricChart<Point: Decodable>: Decodable {
    let kind: String
    let points: [Point]
}

struct BaselineMetricChartPoint: Decodable, Identifiable {
    let date: String?
    let value: Double?
    let baselineValue: Double?
    let baselineLowerBound: Double?
    let baselineUpperBound: Double?
    let comparison: String?

    var id: String { date ?? "metric-\(value?.clean ?? "missing")" }

    enum CodingKeys: String, CodingKey {
        case date
        case value
        case baselineValue = "baseline_value"
        case baselineLowerBound = "baseline_lower_bound"
        case baselineUpperBound = "baseline_upper_bound"
        case comparison
    }
}

struct BaselineMetricDistribution: Decodable {
    let withinCount: Int?
    let belowCount: Int?
    let aboveCount: Int?
    let missingCount: Int?

    enum CodingKeys: String, CodingKey {
        case withinCount = "within_count"
        case belowCount = "below_count"
        case aboveCount = "above_count"
        case missingCount = "missing_count"
    }
}

struct MetricCoverage: Decodable {
    let expectedDays: Int?
    let validDays: Int?

    enum CodingKeys: String, CodingKey {
        case expectedDays = "expected_days"
        case validDays = "valid_days"
    }
}

struct StrainDetail: Decodable {
    let timeframe: String
    let start: String
    let end: String
    let summary: StrainSummary
    let chart: StrainChart
    let components: StrainComponents
    let trainingContext: StrainTrainingContext
    let contributors: [WorkoutSummary]

    enum CodingKeys: String, CodingKey {
        case timeframe
        case start
        case end
        case summary
        case chart
        case components
        case trainingContext = "training_context"
        case contributors
    }
}

struct StrainSummary: Decodable {
    let title: String?
    let primaryValue: Double?
    let loadPoints: Double?
    let targetLoadPoints: Double?
    let progressRatio: Double?
    let loadBand: String?
    let status: String?
    let dataQuality: String?
    let progressLoadPoints: Double?
    let chronicLoadPoints: Double?
    let acuteLoadPoints: Double?
    let averageWeeklyLoad: Double?
    let weekCount: Int?

    enum CodingKeys: String, CodingKey {
        case title
        case primaryValue = "primary_value"
        case loadPoints = "load_points"
        case targetLoadPoints = "target_load_points"
        case progressRatio = "progress_ratio"
        case loadBand = "load_band"
        case status
        case dataQuality = "data_quality"
        case progressLoadPoints = "progress_load_points"
        case chronicLoadPoints = "chronic_load_points"
        case acuteLoadPoints = "acute_load_points"
        case averageWeeklyLoad = "average_weekly_load"
        case weekCount = "week_count"
    }
}

struct StrainChart: Decodable {
    let kind: String
    let targetLoadPoints: Double?
    let points: [StrainChartPoint]

    enum CodingKeys: String, CodingKey {
        case kind
        case targetLoadPoints = "target_load_points"
        case points
    }
}

struct StrainChartPoint: Decodable, Identifiable {
    let date: String?
    let weekStartDate: String?
    let monthStartDate: String?
    let loadPoints: Double?
    let loadBand: String?
    let averageWeeklyLoad: Double?
    let totalLoadPoints: Double?

    enum CodingKeys: String, CodingKey {
        case date
        case weekStartDate = "week_start_date"
        case monthStartDate = "month_start_date"
        case loadPoints = "load_points"
        case loadBand = "load_band"
        case averageWeeklyLoad = "average_weekly_load"
        case totalLoadPoints = "total_load_points"
    }

    var id: String {
        date ?? weekStartDate ?? monthStartDate ?? "\(loadPoints ?? -1)-\(averageWeeklyLoad ?? -1)"
    }
}

struct StrainComponents: Decodable {
    let items: [StrainComponentItem]
}

struct StrainComponentItem: Decodable, Identifiable {
    let key: String
    let label: String
    let loadPoints: Double
    let share: Double?

    enum CodingKeys: String, CodingKey {
        case key
        case label
        case loadPoints = "load_points"
        case share
    }

    var id: String { key }
}

struct StrainTrainingContext: Decodable {
    let totalLoadPoints: Double?
    let averageDailyLoad: Double?
    let latestTargetLoadPoints: Double?
    let latestLoadBand: String?

    enum CodingKeys: String, CodingKey {
        case totalLoadPoints = "total_load_points"
        case averageDailyLoad = "average_daily_load"
        case latestTargetLoadPoints = "latest_target_load_points"
        case latestLoadBand = "latest_load_band"
    }
}

struct ReadinessDetail: Decodable {
    let timeframe: String
    let summary: ReadinessSummary
    let chart: MetricChart<ReadinessChartPoint>
    let components: ScoreComponents
    let context: ReadinessContext
    let reasons: [ScoreReason]
}

struct ReadinessSummary: Decodable {
    let title: String?
    let primaryValue: Double?
    let readinessBand: String?
    let trend: String?
    let lowDays: Int?
    let highDays: Int?

    enum CodingKeys: String, CodingKey {
        case title
        case primaryValue = "primary_value"
        case readinessBand = "readiness_band"
        case trend
        case lowDays = "low_days"
        case highDays = "high_days"
    }
}

struct ReadinessChartPoint: Decodable, Identifiable {
    let date: String?
    let monthStartDate: String?
    let score: Double?
    let averageScore: Double?
    let readinessBand: String?
    let key: String?
    let label: String?

    enum CodingKeys: String, CodingKey {
        case date
        case monthStartDate = "month_start_date"
        case score
        case averageScore = "average_score"
        case readinessBand = "readiness_band"
        case key
        case label
    }

    var id: String {
        date ?? monthStartDate ?? key ?? "\(score ?? -1)-\(averageScore ?? -1)"
    }
}

struct ScoreComponents: Decodable {
    let items: [ScoreComponentItem]
    let averageItems: [ScoreComponentItem]

    enum CodingKeys: String, CodingKey {
        case items
        case averageItems = "average_items"
    }
}

struct ScoreComponentItem: Decodable, Identifiable {
    let key: String
    let label: String
    let score: Double
    let message: String?

    var id: String { key }
}

struct ReadinessContext: Decodable {
    let sleepDebtMinutes: Double?
    let sleepDebtMinutes7d: Double?
    let hrvBaselineRelation: String?
    let rhrBaselineRelation: String?
    let loadRatio: Double?
    let yesterdayLoad: Double?
    let confidencePhase: String?

    enum CodingKeys: String, CodingKey {
        case sleepDebtMinutes = "sleep_debt_minutes"
        case sleepDebtMinutes7d = "sleep_debt_minutes_7d"
        case hrvBaselineRelation = "hrv_baseline_relation"
        case rhrBaselineRelation = "rhr_baseline_relation"
        case loadRatio = "load_ratio"
        case yesterdayLoad = "yesterday_load"
        case confidencePhase = "confidence_phase"
    }

    var sleepDebtValue: Double? {
        sleepDebtMinutes ?? sleepDebtMinutes7d
    }
}

struct SleepDetail: Decodable {
    let timeframe: String
    let summary: SleepSummary
    let chart: SleepChart
    let components: ScoreComponents
    let context: SleepContext
    let reasons: [ScoreReason]
}

struct SleepSummary: Decodable {
    let title: String?
    let primaryValue: Double?
    let sleepBand: String?
    let status: String?
    let averageSleepMinutes: Double?
    let sleepMinutes: Double?
    let targetSleepMinutes: Double?
    let targetMetNights: Int?
    let sleptNights: Int?
    let sleepDebtMinutes: Double?
    let bedtime: String?
    let wakeTime: String?
    let dataQuality: String?

    enum CodingKeys: String, CodingKey {
        case title
        case primaryValue = "primary_value"
        case sleepBand = "sleep_band"
        case status
        case averageSleepMinutes = "average_sleep_minutes"
        case sleepMinutes = "sleep_minutes"
        case targetSleepMinutes = "target_sleep_minutes"
        case targetMetNights = "target_met_nights"
        case sleptNights = "slept_nights"
        case sleepDebtMinutes = "sleep_debt_minutes"
        case bedtime
        case wakeTime = "wake_time"
        case dataQuality = "data_quality"
    }
}

struct SleepChart: Decodable {
    let kind: String
    let points: [SleepChartPoint]
    let stageSummary: [SleepStageSummary]?

    enum CodingKeys: String, CodingKey {
        case kind
        case points
        case stageSummary = "stage_summary"
    }
}

struct SleepChartPoint: Decodable, Identifiable {
    let date: String?
    let monthStartDate: String?
    let stage: String?
    let startClock: String?
    let endClock: String?
    let startMinute: Int?
    let offsetStartMinutes: Double?
    let offsetEndMinutes: Double?
    let sleepStartMinute: Int?
    let sleepEndMinute: Int?
    let bedtime: String?
    let wakeTime: String?
    let durationMinutes: Double?
    let targetSleepMinutes: Double?
    let averageScore: Double?
    let averageSleepMinutes: Double?
    let sleepBand: String?

    enum CodingKeys: String, CodingKey {
        case date
        case monthStartDate = "month_start_date"
        case stage
        case startClock = "start_clock"
        case endClock = "end_clock"
        case startMinute = "start_minute"
        case offsetStartMinutes = "offset_start_minutes"
        case offsetEndMinutes = "offset_end_minutes"
        case sleepStartMinute = "sleep_start_minute"
        case sleepEndMinute = "sleep_end_minute"
        case bedtime
        case wakeTime = "wake_time"
        case durationMinutes = "duration_minutes"
        case targetSleepMinutes = "target_sleep_minutes"
        case averageScore = "average_score"
        case averageSleepMinutes = "average_sleep_minutes"
        case sleepBand = "sleep_band"
    }

    var id: String {
        date ?? monthStartDate ?? "\(stage ?? "stage")-\(startClock ?? "")-\(endClock ?? "")"
    }
}

struct SleepStageSummary: Decodable, Identifiable {
    let type: String
    let minutes: Double

    var id: String { type }
}

struct SleepContext: Decodable {
    let adjustedSleepNeedMinutes: Double?
    let sleepDebtMinutes: Double?
    let targetMetNights: Int?
    let sleptNights: Int?
    let strainAdjustedNights: Int?
    let hrvBaselineRelation: String?
    let rhrBaselineRelation: String?
    let confidencePhase: String?

    enum CodingKeys: String, CodingKey {
        case adjustedSleepNeedMinutes = "adjusted_sleep_need_minutes"
        case sleepDebtMinutes = "sleep_debt_minutes"
        case targetMetNights = "target_met_nights"
        case sleptNights = "slept_nights"
        case strainAdjustedNights = "strain_adjusted_nights"
        case hrvBaselineRelation = "hrv_baseline_relation"
        case rhrBaselineRelation = "rhr_baseline_relation"
        case confidencePhase = "confidence_phase"
    }
}

struct DashboardData {
    let snapshot: DashboardSnapshot
    let metricSummaries: [String: MetricDashboardSummary]
    let workouts: [WorkoutSummary]
    let vo2Max: VO2MaxDetail?
    let connections: DashboardConnections?
    let dateContext: DashboardDateContext
    var dailyBrief: String?

    static let sample = preview()

    static func preview(
        dailyBrief: String? = Self.previewDailyBrief,
        dateContext: DashboardDateContext = .today
    ) -> DashboardData {
        DashboardData(
            snapshot: .sample,
            metricSummaries: [
                "heart_rate": MetricDashboardSummary(current: MetricPoint(value: 75, date: "2026-06-22"), dataQuality: "strong"),
                "skin_temperature_variation": MetricDashboardSummary(current: MetricPoint(value: 0.2, date: "2026-06-22"), dataQuality: "strong")
            ],
            workouts: WorkoutSummary.samples,
            vo2Max: VO2MaxDetail(current: MetricPoint(value: 48.2, date: "2026-06-22"), dataQuality: "strong"),
            connections: DashboardConnections(healthConnections: [
                DashboardHealthConnection(lastSyncAt: "2026-06-22T18:42:00Z")
            ]),
            dateContext: dateContext,
            dailyBrief: dailyBrief
        )
    }

    static func previewWithoutInsights(dateContext: DashboardDateContext = .today) -> DashboardData {
        preview(dailyBrief: nil, dateContext: dateContext)
    }

    private static let previewDailyBrief = "Recovery supports a purposeful day, so build useful strain if it fits your plan while keeping enough margin for a calm evening and strong sleep."
}

extension DashboardData {
    var lastSyncAt: Date? {
        connections?.healthConnections
            .compactMap { DashboardFormatters.parseBackendDateTime($0.lastSyncAt) }
            .max()
    }
}

extension DashboardSnapshot {
    static let sample = DashboardSnapshot(
        userID: "preview",
        date: "2026-06-22",
        dataQuality: "strong",
        metrics: DashboardMetrics(
            steps: 8420,
            activeCalories: 525,
            totalCalories: 2310,
            distanceMeters: 6400,
            restingHeartRate: 51,
            heartRateVariability: 68,
            oxygenSaturation: 97,
            respiratoryRate: 14.6,
            sleepMinutes: 468,
            workoutCount: 1,
            dataQuality: "strong"
        ),
        scores: DashboardScores(
            sleep: DailyScore(value: 88, unit: "score_0_100", status: "ready", confidencePhase: "strong", dataQuality: "strong", components: nil, inputs: nil, reasons: nil),
            strain: DailyScore(value: 18, unit: "load_points", status: "ready", confidencePhase: "strong", dataQuality: "strong", components: nil, inputs: nil, reasons: nil),
            readiness: DailyScore(value: 82, unit: "score_0_100", status: "ready", confidencePhase: "strong", dataQuality: "strong", components: nil, inputs: nil, reasons: nil)
        ),
        strainTarget: StrainTarget(
            targetLoadPoints: 21,
            chronicLoadPoints: 21,
            acuteLoadPoints: 18,
            progressLoadPoints: 18,
            progressRatio: 0.86,
            loadBand: "productive",
            confidencePhase: "strong",
            components: nil,
            inputs: nil
        )
    )
}

extension WorkoutSummary {
    static let samples = [
        WorkoutSummary(
            id: "run-1",
            workoutType: "Run",
            startTime: "2026-06-22T06:42:00Z",
            date: "2026-06-22",
            durationSeconds: 2400,
            distanceMeters: 7200,
            activeCalories: 540,
            heartRate: HeartRateSummary(averageBPM: 151, minBPM: 96, maxBPM: 178),
            intensity: "high",
            strainLoadPoints: 12.4
        ),
        WorkoutSummary(
            id: "ride-1",
            workoutType: "Cycling",
            startTime: "2026-06-20T17:15:00Z",
            date: "2026-06-20",
            durationSeconds: 3180,
            distanceMeters: 18300,
            activeCalories: 610,
            heartRate: HeartRateSummary(averageBPM: 139, minBPM: 84, maxBPM: 166),
            intensity: "moderate",
            strainLoadPoints: 9.8
        )
    ]
}
