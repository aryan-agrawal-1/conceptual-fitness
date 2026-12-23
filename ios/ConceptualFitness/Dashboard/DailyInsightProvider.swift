import Foundation
import CryptoKit
import FoundationModels

struct DailyInsightProvider {
    private static let cachePrefix = "dailyInsight.v10."
    private static let cacheKind = "dailyBrief"
    private static let maximumResponseTokens = 80
    private static let maximumCharacters = 260
    private static let maximumWords = 35
    private static let sentenceEnds = CharacterSet(charactersIn: ".!?")

    func exportedInsights(userID: String) -> [DailyInsightExport] {
        let prefix = "\(Self.cachePrefix)\(userID)."
        return UserDefaults.standard.dictionaryRepresentation()
            .compactMap { key, value -> DailyInsightExport? in
                guard key.hasPrefix(prefix), let data = value as? Data,
                      let entry = try? JSONDecoder().decode(CachedInsight.self, from: data),
                      entry.userID == userID
                else { return nil }
                return DailyInsightExport(
                    date: entry.date,
                    slot: entry.slot,
                    kind: entry.kind,
                    text: entry.text,
                    generatedAt: entry.generatedAt
                )
            }
            .sorted { ($0.date, $0.slot, $0.kind) < ($1.date, $1.slot, $1.kind) }
    }

    func cachedDailyBriefForCurrentSlot(userID: String, now: Date = Date()) -> String? {
        let slot = BriefSlot(date: now)
        guard let entry = storedInsight(forKey: lastCacheKey(userID: userID, slot: slot), userID: userID, slot: slot)?.entry,
              allowedSnapshotDates(for: slot, now: now).contains(entry.date)
        else { return nil }
        return entry.text
    }

    func cachedDailyBrief(for snapshot: DashboardSnapshot, now: Date = Date()) -> String? {
        missingScoreBrief(for: snapshot) ?? cachedInsight(for: snapshot, slot: BriefSlot(date: now))?.entry.text
    }

    func dailyBrief(for bundle: DashboardBundle, now: Date = Date()) async -> String? {
        let snapshot = bundle.snapshot
        let slot = BriefSlot(date: now)
        debugLog("dailyBrief requested user=\(snapshot.userID) date=\(snapshot.date) slot=\(slot.rawValue) cacheable=\(snapshot.isCacheableForDailyInsight)")
        let context = DailyInsightContext(bundle: bundle, slot: slot).promptBlock
        let fingerprint = SHA256.hash(data: Data(context.utf8)).map { String(format: "%02x", $0) }.joined()
        if let (entry, data) = cachedInsight(for: snapshot, slot: slot), entry.fingerprint == fingerprint {
            UserDefaults.standard.set(data, forKey: lastCacheKey(userID: snapshot.userID, slot: slot))
            debugLog("dailyBrief cache hit characters=\(entry.text.count)")
            return entry.text
        }

        if let missing = missingScoreBrief(for: snapshot) {
            cache(missing, for: snapshot, slot: slot, fingerprint: fingerprint)
            return missing
        }

        if #available(iOS 26.0, *) {
            if let generated = await generatedSummary(for: bundle, slot: slot, context: context) {
                cache(generated, for: snapshot, slot: slot, fingerprint: fingerprint)
                debugLog("dailyBrief generated characters=\(generated.count)")
                return generated
            }
        } else {
            debugLog("dailyBrief skipped: iOS 26 FoundationModels unavailable on this OS")
        }

        debugLog("dailyBrief unavailable: no cache and no generated text")
        return nil
    }

    func missingScoreBrief(for snapshot: DashboardSnapshot) -> String? {
        switch (snapshot.scores.sleep?.value, snapshot.scores.readiness?.value) {
        case (nil, nil):
            return "Your sleep and readiness scores aren’t available yet, so today’s brief can’t assess your sleep quality or recovery."
        case (nil, _):
            return "Your sleep score isn’t available yet, so today’s brief can’t assess your sleep quality."
        case (_, nil):
            return "Your readiness score isn’t available yet, so today’s brief can’t assess your recovery."
        default:
            return nil
        }
    }

    @available(iOS 26.0, *)
    private func generatedSummary(for bundle: DashboardBundle, slot: BriefSlot, context: String) async -> String? {
        let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
        let availability = String(describing: model.availability)
        debugLog("\(slot.logName) model availability=\(availability)")
        guard model.availability == .available else {
            debugLog("\(slot.logName) generation skipped: model availability=\(availability)")
            return nil
        }

        let prompt = """
        \(slot.task)

        Output rules:
        - Missing, unknown, or unavailable scores are not zero or low; never infer a recovery or sleep-quality assessment from an unavailable score.
        - Write exactly one sentence.
        - Do not use bullet points.
        - Do not quote numeric scores, metric values, component scores, percentages, load points, or thresholds.
        - Write directly to the user with "you" and "your". The tone should feel personal, not like a detached report.
        - Translate the data into compact plain guidance. Say what to do and why in the fewest natural words.
        - Name your dominant limiter or opportunity when one is clear.
        - Prefer natural sentences over compressed clauses. For example: "Your main limiter today is recent training load" instead of "The limiter is recent load."
        - Keep medical language cautious. Do not diagnose illness, injury, sleep disorders, or cardiovascular problems.
        - If data quality or confidence is weak, phrase the recommendation cautiously.
        - Do not echo internal component keys from the data, such as recent_load_fit or illness_anomaly_context.
        - Do name user-facing metrics when they explain the recommendation, such as HRV, resting heart rate, respiratory rate, oxygen saturation, sleep duration, strain, and sleep debt.
        - If an anomaly signal matters, name the metric behind it instead of saying "one recovery signal" or "a metric."

        Current local phase: \(slot.rawValue)

        Domain contract:
        \(Self.domainContract)

        User data:
        \(context)
        """

        do {
            return try await summary(
                for: bundle.snapshot,
                slot: slot,
                stage: "generation",
                model: model,
                instructions: "You write practical wearable-based recovery, sleep, and training guidance for a fitness dashboard. You understand the app's Sleep, Strain, and Readiness scores from their components and personal baselines, then convert them into concise user-facing coaching.",
                prompt: prompt
            )
        } catch {
            return await fallbackSummary(for: bundle, slot: slot, model: model)
        }
    }

    @available(iOS 26.0, *)
    private func fallbackSummary(for bundle: DashboardBundle, slot: BriefSlot, model: SystemLanguageModel) async -> String? {
        let metrics = bundle.snapshot.metrics
        let scores = bundle.snapshot.scores
        let prompt = """
        \(slot.fallbackTask)

        Phase: \(slot.rawValue)
        Sleep score: \(promptText(scores.sleep?.value))
        Readiness score: \(promptText(scores.readiness?.value))
        Strain load: \(promptText(scores.strain?.value))
        Sleep minutes: \(promptText(metrics?.sleepMinutes))
        Resting heart rate: \(promptText(metrics?.restingHeartRate))
        HRV: \(promptText(metrics?.heartRateVariability))
        Recent workouts: \(bundle.recentWorkouts.prefix(3).map { $0.workoutType ?? "workout" }.joined(separator: ", "))

        Missing or unknown scores are unavailable, never zero or low; do not assess recovery or sleep quality from unavailable scores.
        Do not use bullet points or quote the numbers. Write directly to the user. Write exactly one sentence.
        """
        return try? await summary(
            for: bundle.snapshot,
            slot: slot,
            stage: "fallback",
            model: model,
            instructions: "You write concise wearable-based fitness guidance.",
            prompt: prompt
        )
    }

    @available(iOS 26.0, *)
    private func summary(
        for snapshot: DashboardSnapshot,
        slot: BriefSlot,
        stage: String,
        model: SystemLanguageModel,
        instructions: String,
        prompt: String
    ) async throws -> String? {
        debugLog("\(slot.logName) \(stage) promptCharacters=\(prompt.count)")
        do {
            let session = LanguageModelSession(model: model, instructions: instructions)
            let response = try await session.respond(
                to: prompt,
                options: GenerationOptions(temperature: 0.2, maximumResponseTokens: Self.maximumResponseTokens)
            )
            let text = cleaned(response.content)
            debugLog("\(slot.logName) \(stage) completed rawCharacters=\(response.content.count) cleanedCharacters=\(text?.count ?? 0)")
            return missingScoreBrief(for: snapshot) ?? text
        } catch {
            debugLog("\(slot.logName) \(stage) failed: \(describe(error))")
            throw error
        }
    }

    private static let domainContract = """
    Sleep is a 0-100 view of last night's sleep quality and adequacy. It relies most on sleep duration, timing consistency, and sleep continuity because wearables are better at broad sleep-wake patterns than exact sleep stages. Timing and overnight physiology are supporting signals. Sleep stages are useful context but should not override a short, irregular, or broken night.

    Strain is accumulated load, not a 0-100 quality score. More strain is not automatically better. Interpret strain against your weekly target, chronic load, recent training load, and whether load came from cardio, ordinary activity, or muscular work. If weekly strain is already high, favor maintenance or recovery even if sleep looks good.

    Readiness is a personalized estimate of whether your body appears recovered enough for strain today. It combines sleep adequacy and sleep debt, overnight recovery signals, recent training load, illness-like anomaly context, and confidence. Readiness should guide training ambition: strong readiness can support purposeful strain, while low readiness should shift you toward easy movement and recovery.

    HRV is interpreted against the user's own baseline. Higher than usual often supports recovery; suppressed HRV can reflect stress, poor sleep, heavy training load, alcohol, travel, or possible illness. Do not treat one HRV value as a diagnosis.

    Resting heart rate is interpreted against the user's own baseline. Lower or normal values tend to support recovery. Elevated resting heart rate can reflect incomplete recovery, stress, dehydration, heat, alcohol, heavy recent load, or possible illness.

    Respiratory rate and oxygen saturation are anomaly/context signals. If respiratory rate is elevated or oxygen saturation is low, be conservative and suggest recovery-focused behavior without making medical claims.

    Sleep debt means the user may need more recovery even if one score is acceptable. Recent load spikes should make advice more conservative, especially when autonomic signals are also poor.
    """

    private func cleaned(_ text: String) -> String? {
        let collapsed = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        let words = collapsed.split(separator: " ")
        guard words.count > Self.maximumWords else { return String(collapsed.prefix(Self.maximumCharacters)) }

        let clipped = words.prefix(Self.maximumWords)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ",;: "))
        if let withoutFragment = removingDanglingFinalSentence(from: clipped) { return withoutFragment }
        let endsSentence = clipped.unicodeScalars.last.map(Self.sentenceEnds.contains) ?? false
        return endsSentence ? clipped : clipped + "."
    }

    private func removingDanglingFinalSentence(from text: String) -> String? {
        let scalars = text.unicodeScalars
        let ends = scalars.indices.filter { Self.sentenceEnds.contains(scalars[$0]) }.suffix(2)
        guard ends.count == 2, let prior = ends.first, let last = ends.last else { return nil }
        let tail = String(scalars[scalars.index(after: prior)...last])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard tail.split(separator: " ").count <= 3 else { return nil }
        return String(scalars[...prior])
    }

    private func cachedInsight(for snapshot: DashboardSnapshot, slot: BriefSlot) -> (entry: CachedInsight, data: Data)? {
        guard snapshot.isCacheableForDailyInsight,
              let stored = storedInsight(forKey: cacheKey(for: snapshot, slot: slot), userID: snapshot.userID, slot: slot),
              stored.entry.date == snapshot.date
        else { return nil }
        return stored
    }

    private func storedInsight(forKey key: String, userID: String, slot: BriefSlot) -> (entry: CachedInsight, data: Data)? {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entry = try? JSONDecoder().decode(CachedInsight.self, from: data),
              entry.userID == userID,
              entry.slot == slot.rawValue,
              entry.kind == Self.cacheKind,
              !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return (entry, data)
    }

    private func cache(_ text: String, for snapshot: DashboardSnapshot, slot: BriefSlot, fingerprint: String) {
        guard snapshot.isCacheableForDailyInsight else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let entry = CachedInsight(
            userID: snapshot.userID,
            date: snapshot.date,
            slot: slot.rawValue,
            kind: Self.cacheKind,
            text: trimmed,
            fingerprint: fingerprint,
            generatedAt: Date()
        )
        guard let data = try? JSONEncoder().encode(entry) else { return }
        UserDefaults.standard.set(data, forKey: cacheKey(for: snapshot, slot: slot))
        UserDefaults.standard.set(data, forKey: lastCacheKey(userID: snapshot.userID, slot: slot))
    }

    private func cacheKey(for snapshot: DashboardSnapshot, slot: BriefSlot) -> String {
        "\(Self.cachePrefix)\(snapshot.userID).\(snapshot.date).\(slot.rawValue).\(Self.cacheKind)"
    }

    private func lastCacheKey(userID: String, slot: BriefSlot) -> String {
        "\(Self.cachePrefix)last.\(userID).\(slot.rawValue).\(Self.cacheKind)"
    }

    private func allowedSnapshotDates(for slot: BriefSlot, now: Date) -> [String] {
        var dates = [now]
        if slot == .evening, Calendar.current.component(.hour, from: now) < 4,
           let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) {
            dates.append(yesterday)
        }
        return dates.map(ScoreDateFormatters.apiDate.string)
    }

    private func debugLog(_ message: String) {
        #if DEBUG
        print("[DailyInsightProvider] \(message)")
        #endif
    }

    private func describe(_ error: Error) -> String {
        if #available(iOS 26.0, *),
           let generationError = error as? LanguageModelSession.GenerationError {
            let details = [
                "description=\(generationError.errorDescription ?? "nil")",
                "failureReason=\(generationError.failureReason ?? "nil")",
                "recoverySuggestion=\(generationError.recoverySuggestion ?? "nil")",
                "raw=\(String(describing: generationError))",
            ]
            return details.joined(separator: "; ")
        }
        return String(describing: error)
    }
}

struct DailyInsightExport: Encodable {
    let date: String
    let slot: String
    let kind: String
    let text: String
    let generatedAt: Date

    enum CodingKeys: String, CodingKey {
        case date, slot, kind, text
        case generatedAt = "generated_at"
    }
}

private struct DailyInsightContext {
    let bundle: DashboardBundle
    let slot: BriefSlot

    var promptBlock: String {
        let snapshot = bundle.snapshot
        return [
            "Snapshot:",
            "- date: \(snapshot.date)",
            "- dashboard_data_quality: \(snapshot.dataQuality ?? "unknown")",
            "- phase: \(slot.rawValue)",
            "",
            "Score components and inputs:",
            scoreSection(name: "sleep", score: snapshot.scores.sleep),
            scoreSection(name: "readiness", score: snapshot.scores.readiness),
            scoreSection(name: "strain", score: snapshot.scores.strain),
            strainTargetSection(snapshot.strainTarget),
            "",
            "Key metrics:",
            metricsBlock,
            "",
            "Recent workout context:",
            workoutsBlock,
            "",
            "Interpretive signals:",
            interpretationBlock,
        ].joined(separator: "\n")
    }

    private var metricsBlock: String {
        let metrics = bundle.snapshot.metrics
        var lines = [
            "- steps: \(promptText(metrics?.steps))",
            "- active_calories: \(promptText(metrics?.activeCalories))",
            "- total_calories: \(promptText(metrics?.totalCalories))",
            "- distance_meters: \(promptText(metrics?.distanceMeters))",
            "- resting_heart_rate: \(promptText(metrics?.restingHeartRate))",
            "- heart_rate_variability: \(promptText(metrics?.heartRateVariability))",
            "- oxygen_saturation: \(promptText(metrics?.oxygenSaturation))",
            "- respiratory_rate: \(promptText(metrics?.respiratoryRate))",
            "- sleep_minutes: \(promptText(metrics?.sleepMinutes))",
            "- workout_count: \(promptText(metrics?.workoutCount))",
            "- metrics_data_quality: \(metrics?.dataQuality ?? "unknown")",
            "- vo2_max_current: \(promptText(bundle.vo2Max?.current?.value))",
            "- vo2_max_data_quality: \(bundle.vo2Max?.dataQuality ?? "unknown")",
        ]

        for key in bundle.metricSummaries.keys.sorted() {
            guard let summary = bundle.metricSummaries[key] else { continue }
            lines.append("- metric_summary.\(key).current: \(promptText(summary.current?.value)); quality: \(summary.dataQuality ?? "unknown")")
        }
        return lines.joined(separator: "\n")
    }

    private var workoutsBlock: String {
        let workouts = bundle.recentWorkouts.prefix(5)
        guard !workouts.isEmpty else { return "- no recent workouts supplied" }
        return workouts.map { workout in
            "- \(workout.workoutType ?? "workout") on \(workout.date ?? "unknown date"); duration_seconds: \(promptText(workout.durationSeconds)); active_calories: \(promptText(workout.activeCalories)); distance_meters: \(promptText(workout.distanceMeters)); intensity: \(workout.intensity ?? "unknown"); avg_hr: \(promptText(workout.heartRate?.averageBPM)); max_hr: \(promptText(workout.heartRate?.maxBPM))"
        }.joined(separator: "\n")
    }

    private var interpretationBlock: String {
        let scores = bundle.snapshot.scores
        let readinessDrivers = driverSummary(
            components: scores.readiness?.components,
            preferredOrder: [
                ("illness_anomaly_context", "recovery anomaly context"),
                ("autonomic_recovery", "overnight recovery signals"),
                ("sleep_adequacy_debt", "sleep adequacy and sleep debt"),
                ("recent_load_fit", "recent training load"),
                ("confidence", "personal baseline confidence"),
            ]
        )
        let sleepDrivers = driverSummary(
            components: scores.sleep?.components,
            preferredOrder: [
                ("duration", "sleep duration"),
                ("regularity", "sleep timing consistency"),
                ("continuity", "sleep continuity"),
                ("timing", "bedtime timing"),
                ("physiology", "overnight recovery signals"),
                ("stages", "sleep stage estimate"),
            ]
        )
        let strainDrivers = strainDriverSummary(scores.strain?.components)
        let strainTarget = bundle.snapshot.strainTarget
        let autonomicRecovery = scores.readiness?.components?["autonomic_recovery"]?.objectValue
        return [
            "- sleep_overall: \(scoreBand(scores.sleep?.value)); plain_language_sleep_drivers: \(sleepDrivers)",
            "- readiness_overall: \(scoreBand(scores.readiness?.value)); plain_language_readiness_drivers: \(readinessDrivers)",
            "- current_strain_load: \(promptText(scores.strain?.value)); plain_language_strain_sources: \(strainDrivers)",
            "- weekly_training_load: \(strainTarget?.loadBand ?? "unknown"); weekly_progress_ratio: \(promptText(strainTarget?.progressRatio)); target_load_points: \(promptText(strainTarget?.targetLoadPoints)); progress_load_points: \(promptText(strainTarget?.progressLoadPoints))",
            "- hrv_signal: \(baselineSignal(autonomicRecovery?["hrv"]))",
            "- resting_hr_signal: \(baselineSignal(autonomicRecovery?["rhr"]))",
            "- anomaly_signals: \(anomalySignals(scores.readiness?.components?["illness_anomaly_context"]))",
            "- confidence_phase: readiness=\(scores.readiness?.confidencePhase ?? "unknown"), sleep=\(scores.sleep?.confidencePhase ?? "unknown"), strain=\(scores.strain?.confidencePhase ?? "unknown")",
        ].joined(separator: "\n")
    }

    private func scoreSection(name: String, score: DailyScore?) -> String {
        guard let score else { return "\(name): missing" }
        return [
            "\(name):",
            "- value: \(promptText(score.value)); unit: \(score.unit ?? "unknown"); status: \(score.status ?? "unknown"); confidence: \(score.confidencePhase ?? "unknown"); data_quality: \(score.dataQuality ?? "unknown")",
            "- reasons: \(reasonSummary(score.reasons))",
            "- components: \(formatJSON(.object(score.components ?? [:])))",
            "- inputs: \(formatJSON(.object(score.inputs ?? [:])))",
        ].joined(separator: "\n")
    }

    private func strainTargetSection(_ target: StrainTarget?) -> String {
        guard let target else { return "strain_target: missing" }
        return [
            "strain_target:",
            "- target_load_points: \(promptText(target.targetLoadPoints)); chronic_load_points: \(promptText(target.chronicLoadPoints)); acute_load_points: \(promptText(target.acuteLoadPoints)); progress_load_points: \(promptText(target.progressLoadPoints)); progress_ratio: \(promptText(target.progressRatio)); load_band: \(target.loadBand ?? "unknown"); confidence: \(target.confidencePhase ?? "unknown")",
            "- components: \(formatJSON(.object(target.components ?? [:])))",
            "- inputs: \(formatJSON(.object(target.inputs ?? [:])))",
        ].joined(separator: "\n")
    }

    private func reasonSummary(_ reasons: [ScoreReason]?) -> String {
        guard let reasons, !reasons.isEmpty else { return "none" }
        return reasons.map { reason in
            "\(reason.code ?? "unknown")(\(reason.severity ?? "unknown"), \(reason.direction ?? "unknown")): \(reason.message ?? "")"
        }.joined(separator: "; ")
    }

    private func driverSummary(components: [String: JSONValue]?, preferredOrder: [(key: String, label: String)]) -> String {
        guard let components else { return "unknown" }
        let scored = preferredOrder.compactMap { item -> String? in
            guard let score = components[item.key]?.objectValue?["score"]?.doubleValue else { return nil }
            return "\(item.label) \(scoreBand(score))"
        }
        return scored.isEmpty ? "unknown" : scored.joined(separator: ", ")
    }

    private func strainDriverSummary(_ components: [String: JSONValue]?) -> String {
        guard let components else { return "unknown" }
        let keys: [(key: String, label: String)] = [
            ("cardio_load", "cardio load"),
            ("source_zone_load", "provider zone load"),
            ("daily_activity_load", "ordinary activity"),
            ("muscular_load", "strength or muscular load"),
            ("rpe_load", "reported effort load"),
            ("total_load", "total strain"),
        ]
        let parts = keys.compactMap { key, label -> String? in
            guard let value = components[key] else { return nil }
            if let object = value.objectValue {
                if let load = object["load_points"]?.doubleValue {
                    return "\(label)=\(promptText(load))"
                }
                return "\(label)=available"
            }
            if case .null = value {
                return "\(label)=missing"
            }
            return "\(label)=\(formatJSON(value))"
        }
        return parts.isEmpty ? "unknown" : parts.joined(separator: ", ")
    }

    private func baselineSignal(_ value: JSONValue?) -> String {
        guard let object = value?.objectValue else { return "unknown" }
        let score = object["score"]?.doubleValue
        let baseline = object["baseline"]?.doubleValue ?? object["median"]?.doubleValue
        let observed = object["value"]?.doubleValue
        return "score_band=\(scoreBand(score)); observed=\(promptText(observed)); baseline=\(promptText(baseline))"
    }

    private func anomalySignals(_ value: JSONValue?) -> String {
        guard let object = value?.objectValue else { return "unknown" }
        let anomalies = (object["anomalies"]?.arrayValue ?? []).map(anomalyLabel).joined(separator: ", ")
        return anomalies.isEmpty ? "none" : anomalies
    }

    private func anomalyLabel(_ anomaly: JSONValue) -> String {
        switch formatJSON(anomaly) {
        case "oxygen_saturation_low": return "oxygen saturation is low"
        case "respiratory_rate_elevated": return "respiratory rate is elevated"
        case "hrv_suppressed": return "HRV is suppressed"
        case "resting_hr_elevated": return "resting heart rate is elevated"
        case "illness_tag": return "illness tag is present"
        case let other: return other.displayTitle.lowercased()
        }
    }

    private func scoreBand(_ value: Double?) -> String {
        guard let value else { return "unknown" }
        if value >= 85 { return "strong" }
        if value >= 70 { return "solid" }
        if value >= 55 { return "limited" }
        return "low"
    }

    private func formatJSON(_ value: JSONValue) -> String {
        switch value {
        case .string(let string): return string
        case .number(let number): return number.clean
        case .bool(let bool): return bool ? "true" : "false"
        case .null: return "null"
        case .array(let array):
            return "[" + array.prefix(12).map(formatJSON).joined(separator: ", ") + (array.count > 12 ? ", ..." : "") + "]"
        case .object(let object):
            let parts = object.keys.sorted().prefix(40).map { key in
                "\(key): \(formatJSON(object[key] ?? .null))"
            }
            return "{" + parts.joined(separator: ", ") + (object.count > 40 ? ", ..." : "") + "}"
        }
    }
}

private func promptText(_ value: Double?) -> String {
    value?.clean ?? "unknown"
}

private func promptText(_ value: Int?) -> String {
    value.map(String.init) ?? "unknown"
}

private enum BriefSlot: String {
    case daytime
    case evening

    init(date: Date) {
        let hour = Calendar.current.component(.hour, from: date)
        self = hour >= 4 && hour < 18 ? .daytime : .evening
    }

    var task: String {
        switch self {
        case .daytime:
            return "Write exactly one daily health coaching sentence in 25 to 35 words. Tell the user what to aim for today and why."
        case .evening:
            return "Write exactly one evening health coaching sentence in 25 to 35 words. Tell the user how to wind down tonight and why."
        }
    }

    var fallbackTask: String {
        "Write exactly one practical \(self == .evening ? "evening" : "daily") health coaching sentence in 25 to 35 words."
    }

    var logName: String {
        self == .evening ? "eveningBrief" : "dayBrief"
    }
}

private struct CachedInsight: Codable {
    let userID: String
    let date: String
    let slot: String
    let kind: String
    let text: String
    let fingerprint: String
    let generatedAt: Date
}

private extension DashboardSnapshot {
    var isCacheableForDailyInsight: Bool {
        userID != "preview"
    }
}
