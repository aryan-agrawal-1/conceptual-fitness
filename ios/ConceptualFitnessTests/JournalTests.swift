import XCTest
@testable import ConceptualFitness

private func booleanField(_ label: String) -> JournalFieldData {
    JournalFieldData(id: "answer", label: label, inputType: "boolean", minimum: nil, maximum: nil,
                     units: [], ratingLabels: [])
}

private func ratingField(_ label: String) -> JournalFieldData {
    JournalFieldData(id: "answer", label: label, inputType: "rating", minimum: 1, maximum: 5, units: [],
                     ratingLabels: ["Very low", "Low", "Okay", "Good", "Very good"])
}

private func behaviour(_ id: String, category: String = "wellbeing", answer: JournalFieldData? = nil,
                       presentation: String = "standard", statistical: Bool = true) -> JournalBehaviourData {
    JournalBehaviourData(id: id, categoryId: category, label: id, question: "\(id)?",
                         answer: answer ?? booleanField(id), details: [], presentation: presentation,
                         discreetLabel: "Private input", statisticalInput: statistical)
}

private let testCatalogue = JournalCatalogueData(
    version: 1, schemaVersion: 1,
    categories: [
        JournalCategoryData(id: "wellbeing", label: "Wellbeing", requiresOptIn: false),
        JournalCategoryData(id: "substances", label: "Substances", requiresOptIn: true),
        JournalCategoryData(id: "reflection", label: "Reflection", requiresOptIn: true),
    ],
    behaviours: [
        behaviour("mood", answer: ratingField("Mood")),
        behaviour("stress", answer: ratingField("Stress")),
        behaviour("energy", answer: ratingField("Energy")),
        behaviour("screen_in_bed"),
        behaviour("worked_late"),
        behaviour("night_shift"),
        behaviour("travel"),
        behaviour("sauna"),
        behaviour("caffeine", category: "substances", presentation: "discreet"),
        behaviour("daily_note", category: "reflection", presentation: "discreet", statistical: false),
    ],
    units: [JournalUnitData(id: "mg", label: "Milligrams", canonicalUnit: "mg", multiplier: 1),
            JournalUnitData(id: "g", label: "Grams", canonicalUnit: "mg", multiplier: 1000)])

private func response(_ id: String, day: String, answer: JournalAnswerData?,
                      missing: String? = nil) -> JournalResponseData {
    JournalResponseData(catalogueVersion: 1, journalDate: day, timezone: "Europe/London",
                        recordedAt: "2026-11-02T08:00:00.000Z", behaviourId: id, answer: answer,
                        missingReason: missing)
}

private func entry(_ id: String, day: String, answer: JournalAnswerData? = .init(type: "boolean", value: .boolean(true)),
                   missing: String? = nil, deleted: Bool = false, stamp: String = "2026-11-02T08:00:00.000Z",
                   mutation: String = UUID().uuidString.lowercased()) -> JournalEntryData {
    JournalEntryData(journalDate: day, behaviourId: id, editedAt: stamp, mutationId: mutation, deleted: deleted,
                     response: deleted ? nil : response(id, day: day, answer: answer, missing: missing))
}

private func setting(_ key: String, _ value: Bool = true) -> JournalSettingData {
    JournalSettingData(key: key, value: value, editedAt: "2026-11-02T08:00:00.000Z",
                       mutationId: UUID().uuidString.lowercased())
}

private func snapshot(entries: [JournalEntryData] = [], settings: [JournalSettingData] = [],
                      goals: [String] = [], completions: [JournalCompletionData] = []) -> JournalSnapshot {
    var value = JournalSnapshot()
    value.catalogue = testCatalogue
    value.timezone = "Europe/London"
    value.goals = goals
    value.entries = entries
    value.preferences = settings
    value.completions = completions
    return value
}

private func completion(_ day: String, completed: Bool = true, first: String = "2026-11-02T08:00:00.000Z",
                        timezone: String = "Europe/London", pending: Bool = false) -> JournalCompletionData {
    JournalCompletionData(journalDate: day, completed: completed, firstCompletedAt: first, timezone: timezone,
                          editedAt: first, mutationId: UUID().uuidString.lowercased(), pending: pending)
}

private func answeredDay(_ day: String, count: Int = 5) -> [JournalEntryData] {
    ["mood", "stress", "energy", "worked_late", "screen_in_bed", "travel"].prefix(count).map { entry($0, day: day) }
}

private func londonDate(_ value: String) -> Date {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "Europe/London")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.date(from: value)!
}

final class JournalDaysTests: XCTestCase {
    private let today = "2026-11-02"

    func testDayStatesAreDistinct() {
        let value = snapshot(entries: answeredDay("2026-10-30") + answeredDay("2026-10-31", count: 2), completions: [completion("2026-10-30")])
        let index = JournalDayIndex(value, today: today)
        XCTAssertEqual(index.status("2026-10-30"), .completed)
        XCTAssertEqual(index.status("2026-10-31"), .incomplete)
        XCTAssertEqual(index.status("2026-11-01"), .missing)
        XCTAssertEqual(index.status(today), .notStarted)
        XCTAssertEqual(index.status("2026-11-03"), .upcoming)
    }

    func testDaysBeforeFirstUseAreNeutralAndBackfillingMovesTheStart() {
        let index = JournalDayIndex(snapshot(entries: answeredDay("2026-10-30", count: 1)), today: today)
        XCTAssertEqual(index.status("2026-10-29"), .notStarted)
        XCTAssertEqual(index.status("2026-10-31"), .missing)
        let backfilled = JournalDayIndex(snapshot(entries: answeredDay("2026-10-30", count: 1)
                                                  + answeredDay("2026-10-20", count: 1)), today: today)
        XCTAssertEqual(backfilled.status("2026-10-25"), .missing)
    }

    func testFiveAnswersWithoutTheActionStayIncomplete() {
        let index = JournalDayIndex(snapshot(entries: answeredDay(today)), today: today)
        XCTAssertEqual(index.status(today), .incomplete)
    }

    func testCompletionNeedsFiveEvenWhenAnotherDeviceClearedAnswers() {
        let value = snapshot(entries: answeredDay(today, count: 4), completions: [completion(today)])
        XCTAssertEqual(JournalDayIndex(value, today: today).status(today), .incomplete)
    }

    func testWithdrawnCompletionReadsIncomplete() {
        let value = snapshot(entries: answeredDay(today), completions: [completion(today, completed: false)])
        XCTAssertEqual(JournalDayIndex(value, today: today).status(today), .incomplete)
    }

    func testDeletedAnswersDoNotCountAsUse() {
        let index = JournalDayIndex(snapshot(entries: [entry("mood", day: "2026-10-20", deleted: true)]), today: today)
        XCTAssertEqual(index.status("2026-10-25"), .notStarted)
    }

    func testTodayAndYesterdayAreNeverLate() {
        XCTAssertFalse(JournalCheckIn.isLate(completion("2026-11-02", first: "2026-11-02T08:00:00.000Z")))
        XCTAssertFalse(JournalCheckIn.isLate(completion("2026-11-01", first: "2026-11-02T08:00:00.000Z")))
    }

    func testCompletionIsLateOnlyAfterTheFollowingCalendarDay() {
        XCTAssertFalse(JournalCheckIn.isLate(completion("2026-11-01", first: "2026-11-02T23:30:00.000Z")))
        XCTAssertTrue(JournalCheckIn.isLate(completion("2026-11-01", first: "2026-11-03T00:30:00.000Z")))
        XCTAssertFalse(JournalCheckIn.isLate(completion("2026-11-01", first: "2026-11-03T00:30:00.000Z",
                                                        timezone: "America/New_York")))
    }

    func testMonthGridLinesUpWeekdaysAndLeapYears() {
        XCTAssertEqual(JournalDay.monthGrid("2026-11-15", firstWeekday: 1).prefix(1), ["2026-11-01"])
        let monday = JournalDay.monthGrid("2026-11-15", firstWeekday: 2)
        XCTAssertEqual(monday.prefix(6).compactMap { $0 }.count, 0)
        XCTAssertEqual(monday[6], "2026-11-01")
        XCTAssertEqual(JournalDay.monthGrid("2028-02-01", firstWeekday: 1).compactMap { $0 }.last, "2028-02-29")
        XCTAssertEqual(JournalDay.shiftMonth("2026-01-31", by: -1), "2025-12-01")
        XCTAssertEqual(JournalDay.shiftMonth("2026-12-15", by: 1), "2027-01-01")
        XCTAssertEqual(JournalDay.weekdaySymbols(firstWeekday: 2).count, 7)
    }
}

final class JournalStreakTests: XCTestCase {
    private func onTime(_ day: String, completed: Bool = true) -> JournalCompletionData {
        completion(day, completed: completed, first: "\(day)T12:00:00.000Z")
    }

    private func late(_ day: String) -> JournalCompletionData {
        completion(day, first: "\(JournalDay.next(JournalDay.next(day)))T12:00:00.000Z")
    }

    private func days(_ values: String...) -> [JournalCompletionData] { values.map { onTime($0) } }

    func testNoHistoryHasNoStreakAndBothDaysOpen() {
        let streak = JournalStreak([], today: "2026-11-03")
        XCTAssertEqual(streak.current, 0)
        XCTAssertEqual(streak.longest, 0)
        XCTAssertEqual(streak.openDays, ["2026-11-02", "2026-11-03"])
    }

    func testConsecutiveDaysEndingTodayCount() {
        let streak = JournalStreak(days("2026-11-01", "2026-11-02", "2026-11-03"), today: "2026-11-03")
        XCTAssertEqual(streak.current, 3)
        XCTAssertEqual(streak.longest, 3)
        XCTAssertEqual(streak.openDays, [])
    }

    func testOpenYesterdayKeepsTheStreakAliveUntilItsDeadline() {
        let history = days("2026-10-30", "2026-10-31", "2026-11-01")
        let open = JournalStreak(history, today: "2026-11-03")
        XCTAssertEqual(open.current, 3)
        XCTAssertEqual(open.openDays, ["2026-11-02", "2026-11-03"])
        let closed = JournalStreak(history, today: "2026-11-04")
        XCTAssertEqual(closed.current, 0)
        XCTAssertEqual(closed.longest, 3)
    }

    func testTodayCountsWhileYesterdayIsStillOpen() {
        let streak = JournalStreak(days("2026-11-01", "2026-11-03"), today: "2026-11-03")
        XCTAssertEqual(streak.current, 2)
        XCTAssertEqual(streak.longest, 2)
        XCTAssertEqual(streak.openDays, ["2026-11-02"])
    }

    func testMissedDayResetsTheStreakAndKeepsTheLongest() {
        let streak = JournalStreak(days("2026-10-20", "2026-10-21", "2026-10-22", "2026-11-02", "2026-11-03"),
                                   today: "2026-11-03")
        XCTAssertEqual(streak.current, 2)
        XCTAssertEqual(streak.longest, 3)
    }

    func testDeadlineIsTheEndOfTheFollowingCalendarDay() {
        let inTime = completion("2026-11-01", first: "2026-11-02T23:30:00.000Z")
        XCTAssertEqual(JournalStreak([inTime], today: "2026-11-02").current, 1)
        let tooLate = completion("2026-11-01", first: "2026-11-03T00:30:00.000Z")
        XCTAssertEqual(JournalStreak([tooLate], today: "2026-11-03").current, 0)
    }

    func testLateCompletionDoesNotRepairAnOlderStreak() {
        let history = days("2026-10-28", "2026-10-29", "2026-10-31", "2026-11-01") + [late("2026-10-30")]
        let streak = JournalStreak(history, today: "2026-11-01")
        XCTAssertEqual(streak.current, 2)
        XCTAssertEqual(streak.longest, 2)
    }

    func testDayThatDropsBelowFiveKeepsItsCredit() {
        let history = [onTime("2026-11-01"), onTime("2026-11-02", completed: false), onTime("2026-11-03")]
        let streak = JournalStreak(history, today: "2026-11-03")
        XCTAssertEqual(streak.current, 3)
        XCTAssertEqual(streak.openDays, [])
    }

    func testCompletionsCanArriveInAnyOrder() {
        let streak = JournalStreak(days("2026-11-03", "2026-11-01", "2026-11-02"), today: "2026-11-03")
        XCTAssertEqual(streak.current, 3)
        XCTAssertEqual(streak.longest, 3)
    }

    func testRunsCrossClockChangesAndYearEnd() {
        let clockChange = days("2026-10-24", "2026-10-25", "2026-10-26")
        XCTAssertEqual(JournalStreak(clockChange, today: "2026-10-26").current, 3)
        let yearEnd = days("2026-12-31", "2027-01-01")
        XCTAssertEqual(JournalStreak(yearEnd, today: "2027-01-01").current, 2)
    }

    func testSavedTimezoneDecidesTheDeadlineAfterTheProfileMoves() {
        let newYork = completion("2026-11-01", first: "2026-11-03T00:30:00.000Z", timezone: "America/New_York")
        XCTAssertEqual(JournalStreak([newYork], today: "2026-11-02").current, 1)
        XCTAssertEqual(JournalStreak([newYork], today: "2026-11-03").current, 1)
    }

    func testMovingWestKeepsADayAlreadyEarnedAhead() {
        let history = [onTime("2026-11-02"),
                       completion("2026-11-03", first: "2026-11-03T01:00:00.000Z", timezone: "Asia/Tokyo")]
        XCTAssertEqual(JournalStreak(history, today: "2026-11-02").current, 2)
    }

    func testLateDayStaysClosedAfterMovingWest() {
        let streak = JournalStreak([onTime("2026-10-31"), late("2026-11-01")], today: "2026-11-02")
        XCTAssertEqual(streak.current, 0)
        XCTAssertEqual(streak.openDays, ["2026-11-02"])
    }

    func testStreakEndsTonightOnlyWhenYesterdayIsItsLastOpenDay() {
        XCTAssertTrue(JournalStreak(days("2026-11-01"), today: "2026-11-03").endsTonight)
        XCTAssertFalse(JournalStreak(days("2026-11-01"), today: "2026-11-02").endsTonight)
        XCTAssertFalse(JournalStreak(days("2026-11-01", "2026-11-02"), today: "2026-11-03").endsTonight)
        XCTAssertFalse(JournalStreak([], today: "2026-11-03").endsTonight)
    }

    func testStreakOfOnlyTodayDoesNotEndWhenYesterdayCloses() {
        XCTAssertFalse(JournalStreak(days("2026-11-03"), today: "2026-11-03").endsTonight)
        XCTAssertTrue(JournalStreak(days("2026-11-01", "2026-11-03"), today: "2026-11-03").endsTonight)
    }

    private func summary(_ completions: [JournalCompletionData], entries: [JournalEntryData] = [],
                         today: String = "2026-11-03", onboardedAt: Date? = nil) -> JournalStreakSummary {
        JournalStreakSummary(snapshot(entries: entries, completions: completions), today: today, onboardedAt: onboardedAt)
    }

    private func answered(_ values: String...) -> [JournalEntryData] { values.flatMap { answeredDay($0) } }

    func testSummaryWithNoHistoryInvitesAStartWithoutUrgency() {
        let value = summary([], onboardedAt: londonDate("2026-11-03 09:00"))
        XCTAssertEqual(value.count, 0)
        XCTAssertEqual(value.headline, "Light your first streak")
        XCTAssertEqual(value.message, "Check in to get your fire going.")
        XCTAssertEqual(value.action?.day, "2026-11-03")
        XCTAssertEqual(value.action?.title, "Start check-in")
    }

    func testSummaryAfterAResetIsNeutralAndOffersYesterday() {
        let value = summary(days("2026-10-20", "2026-10-21"))
        XCTAssertEqual(value.count, 0)
        XCTAssertEqual(value.headline, "Light it back up")
        XCTAssertEqual(value.message, "Check in to start a new streak.")
        XCTAssertEqual(value.action?.day, "2026-11-02")
        XCTAssertEqual(value.action?.title, "Check in for yesterday")
    }

    func testSummaryWarnsWhenYesterdayIsTheLastChance() {
        let value = summary(days("2026-10-31", "2026-11-01"), entries: answeredDay("2026-11-02", count: 2))
        XCTAssertEqual(value.count, 2)
        XCTAssertEqual(value.message, "Your 2-day streak ends at midnight. Don’t lose it!")
        XCTAssertEqual(value.action, .init(day: "2026-11-02", title: "Check in for yesterday", progress: "2 of 5"))
    }

    func testSummaryNudgesTodayWhenYesterdayIsDone() {
        let value = summary(days("2026-11-01", "2026-11-02"),
                            entries: answered("2026-11-02") + answeredDay("2026-11-03", count: 3))
        XCTAssertEqual(value.count, 2)
        XCTAssertEqual(value.answeredToday, 3)
        XCTAssertEqual(value.message, "Don’t lose your 2-day streak. Check in today.")
        XCTAssertEqual(value.action?.title, "Continue check-in")
    }

    func testSummaryAsksToCompleteOnceFiveAreAnswered() {
        let value = summary(days("2026-11-02"), entries: answered("2026-11-02", "2026-11-03"))
        XCTAssertEqual(value.count, 1)
        XCTAssertEqual(value.action, .init(day: "2026-11-03", title: "Complete check-in", progress: nil))
    }

    func testSummaryHasNoActionWhenTodayAndYesterdayAreDone() {
        let value = summary(days("2026-11-02", "2026-11-03"), entries: answered("2026-11-02", "2026-11-03"))
        XCTAssertEqual(value.count, 2)
        XCTAssertEqual(value.message, "You’re on fire. See you tomorrow.")
        XCTAssertNil(value.action)
    }

    func testSummaryWithOnlyTodayDoneSaysYesterdayStillCounts() {
        let value = summary(days("2026-11-03"), entries: answered("2026-11-03"))
        XCTAssertEqual(value.count, 1)
        XCTAssertEqual(value.message, "Yesterday still counts until midnight.")
        XCTAssertEqual(value.action?.day, "2026-11-02")
    }

    func testSummaryCapsProgressAtTheDailyTarget() {
        let value = summary([], entries: answeredDay("2026-11-03", count: 6))
        XCTAssertEqual(value.answeredToday, 5)
    }

    func testCelebrationTicksUpFromTheStreakBeforeThisDay() {
        let value = JournalStreakCelebration(days("2026-11-01", "2026-11-02", "2026-11-03"), day: "2026-11-03", today: "2026-11-03")
        XCTAssertEqual(value?.from, 2)
        XCTAssertEqual(value?.to, 3)
    }

    func testCelebrationCountsYesterdaysCheckIn() {
        let value = JournalStreakCelebration(days("2026-11-01", "2026-11-02"), day: "2026-11-02", today: "2026-11-03")
        XCTAssertEqual(value?.from, 1)
        XCTAssertEqual(value?.to, 2)
    }

    func testCelebrationStartsFromZeroOnDayOne() {
        let value = JournalStreakCelebration(days("2026-11-03"), day: "2026-11-03", today: "2026-11-03")
        XCTAssertEqual(value?.from, 0)
        XCTAssertEqual(value?.to, 1)
    }

    func testLateCheckInHasNoCelebration() {
        XCTAssertNil(JournalStreakCelebration([late("2026-10-31")], day: "2026-10-31", today: "2026-11-03"))
    }

    func testPastDayNoteSaysEditsCannotRestoreAStreak() {
        XCTAssertEqual(JournalStreak.dayNote(day: "2026-10-30", today: "2026-11-02", completion: nil, isCompleted: false),
                       "You’re editing a past day. Completing it now won’t restore a streak.")
    }

    func testTodayAndYesterdayHaveNoNote() {
        XCTAssertNil(JournalStreak.dayNote(day: "2026-11-02", today: "2026-11-02", completion: nil, isCompleted: false))
        XCTAssertNil(JournalStreak.dayNote(day: "2026-11-01", today: "2026-11-02", completion: nil, isCompleted: false))
    }

    func testNotesSayWhetherAWithdrawnDayKeepsItsCredit() {
        XCTAssertEqual(JournalStreak.dayNote(day: "2026-10-30", today: "2026-11-02",
                                             completion: onTime("2026-10-30", completed: false), isCompleted: false),
                       "This day fell below five answers. Complete it again when you’re ready. Your streak isn’t affected.")
        var lateDay = late("2026-10-30")
        lateDay.completed = false
        XCTAssertEqual(JournalStreak.dayNote(day: "2026-10-30", today: "2026-11-02", completion: lateDay, isCompleted: false),
                       "This day fell below five answers. Complete it again when you’re ready. It doesn’t count toward your streak.")
    }

    func testCompletedDaysOnlyExplainALateCompletion() {
        XCTAssertNil(JournalStreak.dayNote(day: "2026-10-30", today: "2026-11-02",
                                           completion: onTime("2026-10-30"), isCompleted: true))
        XCTAssertEqual(JournalStreak.dayNote(day: "2026-10-30", today: "2026-11-02",
                                             completion: late("2026-10-30"), isCompleted: true),
                       "Completed after its deadline, so this day doesn’t count toward your streak.")
    }
}

final class JournalCheckInScreenTests: XCTestCase {
    private let day = "2026-11-01"

    func testDefaultPinsFillTheScreenWithoutTopUp() {
        let screen = JournalCheckIn.screen(snapshot(), day: day)
        XCTAssertEqual(screen.pinned.count, 5)
        XCTAssertTrue(screen.topUp.isEmpty)
    }

    func testEveryPinnedInputIsShownWhenMoreThanFive() {
        let screen = JournalCheckIn.screen(snapshot(settings: [setting("pin:sauna"), setting("pin:travel")]), day: day)
        XCTAssertEqual(screen.pinned.count, 7)
        XCTAssertTrue(screen.topUp.isEmpty)
    }

    func testFewerThanFivePinnedTopsUpWithoutPinning() {
        let value = snapshot(settings: [setting("pin:mood", false), setting("pin:stress", false)])
        let screen = JournalCheckIn.screen(value, day: day)
        XCTAssertEqual(screen.pinned.count, 3)
        XCTAssertEqual(screen.topUp.count, 2)
        XCTAssertFalse(screen.topUp.contains { JournalDailyList.isPinned($0, in: value) })
    }

    func testPrivatePinsCountTowardFiveAndStayGrouped() {
        let value = snapshot(settings: [setting("pin:mood", false), setting("opt_in:substances")])
        let screen = JournalCheckIn.screen(value, day: day)
        XCTAssertEqual(screen.privatePinned.map(\.title), ["Substances"])
        XCTAssertTrue(screen.topUp.isEmpty)
    }

    func testTopUpStaysStableWhileAnswering() {
        let value = snapshot(settings: [setting("pin:mood", false)])
        let before = JournalCheckIn.screen(value, day: day).topUp.map(\.id)
        var answered = value
        answered.entries = before.map { entry($0, day: day) }
        XCTAssertEqual(JournalCheckIn.screen(answered, day: day).topUp.map(\.id), before)
    }
}

final class JournalPromptTests: XCTestCase {
    private let morning = londonDate("2026-11-02 08:00")

    func testPromptsOnFirstOpenAfterFourWhenYesterdayIsNotDone() {
        XCTAssertTrue(JournalCheckIn.shouldPrompt(snapshot(), now: morning, lastPromptDay: nil))
        XCTAssertTrue(JournalCheckIn.shouldPrompt(snapshot(), now: londonDate("2026-11-02 04:00"), lastPromptDay: "2026-11-01"))
        XCTAssertTrue(JournalCheckIn.shouldPrompt(snapshot(), now: londonDate("2026-11-02 18:00"), lastPromptDay: nil))
    }

    func testNoPromptBeforeFour() {
        XCTAssertFalse(JournalCheckIn.shouldPrompt(snapshot(), now: londonDate("2026-11-02 03:59"), lastPromptDay: nil))
    }

    func testPromptsOnlyOnceADayButTheCheckInStaysDue() {
        XCTAssertFalse(JournalCheckIn.shouldPrompt(snapshot(), now: morning, lastPromptDay: "2026-11-02"))
        XCTAssertTrue(JournalCheckIn.isDue(snapshot(), now: morning))
    }

    func testNoPromptWhenYesterdayIsDoneIncludingSameDayCompletion() {
        let value = snapshot(entries: answeredDay("2026-11-01"), completions: [completion("2026-11-01", first: "2026-11-01T21:00:00.000Z")])
        XCTAssertFalse(JournalCheckIn.shouldPrompt(value, now: morning, lastPromptDay: nil))
        XCTAssertFalse(JournalCheckIn.isDue(value, now: morning))
    }

    func testFiveAnswersWithoutCompletingStillPrompts() {
        XCTAssertTrue(JournalCheckIn.shouldPrompt(snapshot(entries: answeredDay("2026-11-01")), now: morning, lastPromptDay: nil))
    }

    func testNoPromptOnTheDayOfOnboardingOrWithoutACatalogue() {
        XCTAssertFalse(JournalCheckIn.shouldPrompt(snapshot(), now: morning, onboardedAt: londonDate("2026-11-02 07:00"), lastPromptDay: nil))
        XCTAssertTrue(JournalCheckIn.shouldPrompt(snapshot(), now: morning, onboardedAt: londonDate("2026-11-01 23:00"), lastPromptDay: nil))
        XCTAssertFalse(JournalCheckIn.shouldPrompt(JournalSnapshot(), now: morning, lastPromptDay: nil))
    }

    func testBoundaryFollowsProfileTimezoneNotTheDevice() {
        var value = snapshot()
        value.timezone = "Asia/Tokyo"
        XCTAssertTrue(JournalCheckIn.shouldPrompt(value, now: londonDate("2026-11-02 19:30"), lastPromptDay: "2026-11-02"))
        XCTAssertFalse(JournalCheckIn.shouldPrompt(value, now: londonDate("2026-11-02 18:30"), lastPromptDay: "2026-11-02"))
    }

    func testReminderOpensYesterdayUntilItIsDone() {
        XCTAssertEqual(JournalCheckIn.reminderTarget(snapshot(), today: "2026-11-02"), "2026-11-01")
        let value = snapshot(entries: answeredDay("2026-11-01"), completions: [completion("2026-11-01")])
        XCTAssertEqual(JournalCheckIn.reminderTarget(value, today: "2026-11-02"), "2026-11-02")
    }
}

final class JournalReminderPlanTests: XCTestCase {
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Europe/London")!
        return value
    }
    private let morning = JournalReminderSettings(enabled: true, hour: 8, minute: 0)
    private let evening = JournalReminderSettings(enabled: true, hour: 21, minute: 30)

    private func days(_ settings: JournalReminderSettings, _ value: JournalSnapshot,
                      now: String = "2026-11-02 07:00") -> [String] {
        JournalReminderPlan.fireDates(settings, snapshot: value, now: londonDate(now), calendar: calendar)
            .map { JournalCoding.day($0, timezone: "Europe/London") }
    }

    private func assertNamesNoInput(_ content: String) {
        let text = content.lowercased()
        for label in testCatalogue.behaviours.map(\.label) + testCatalogue.categories.map(\.label) {
            XCTAssertFalse(text.contains(label.lowercased()))
        }
    }

    func testContentNeverNamesAnInput() {
        assertNamesNoInput(JournalReminderPlan.title + JournalReminderPlan.body)
    }

    func testOffSchedulesNothingAndOnSchedulesAhead() {
        XCTAssertTrue(days(JournalReminderSettings(), snapshot()).isEmpty)
        XCTAssertEqual(days(morning, snapshot()).count, JournalReminderPlan.horizonDays)
        XCTAssertEqual(days(morning, snapshot()).first, "2026-11-02")
    }

    func testPastTimeTodayStartsTomorrow() {
        XCTAssertEqual(days(morning, snapshot(), now: "2026-11-02 09:00").first, "2026-11-03")
    }

    func testMorningReminderSkipsWhenYesterdayIsDone() {
        let value = snapshot(entries: answeredDay("2026-11-01"), completions: [completion("2026-11-01")])
        XCTAssertEqual(days(morning, value).first, "2026-11-03")
    }

    func testEveningReminderStillFiresForEveningLoggers() {
        let value = snapshot(entries: answeredDay("2026-11-01"), completions: [completion("2026-11-01")])
        XCTAssertEqual(days(evening, value).first, "2026-11-02")
    }

    func testEveningReminderSkipsWhenTodayIsDone() {
        let value = snapshot(entries: answeredDay("2026-11-02"), completions: [completion("2026-11-02")])
        XCTAssertEqual(days(evening, value).first, "2026-11-03")
    }

    func testNothingIsScheduledUntilTheTimezoneIsKnown() {
        XCTAssertTrue(days(morning, JournalSnapshot()).isEmpty)
    }

    private func completed(_ values: String...) -> JournalSnapshot {
        snapshot(completions: values.map { completion($0, first: "\($0)T12:00:00.000Z") })
    }

    private func alertDay(_ value: JournalSnapshot, now: String = "2026-11-03 07:00") -> String? {
        JournalReminderPlan.streakAlert(snapshot: value, now: londonDate(now))?.day
    }

    func testStreakAlertFiresOnTheLastEveningYesterdayCanBeSaved() {
        let alert = JournalReminderPlan.streakAlert(snapshot: completed("2026-10-31", "2026-11-01"),
                                                    now: londonDate("2026-11-03 07:00"))
        XCTAssertEqual(alert?.day, "2026-11-03")
        XCTAssertEqual(alert?.fire, londonDate("2026-11-03 20:00"))
        XCTAssertEqual(alert?.count, 2)
        XCTAssertEqual(alert?.body, "Your 2-day streak ends at midnight. Check in now to keep it.")
    }

    func testStreakAlertWaitsWhileThereIsStillAFullDayLeft() {
        XCTAssertEqual(alertDay(completed("2026-11-02")), "2026-11-04")
        XCTAssertEqual(alertDay(completed("2026-11-02", "2026-11-03")), "2026-11-05")
    }

    func testStreakAlertNeedsAStreakToLose() {
        XCTAssertNil(alertDay(snapshot()))
        XCTAssertNil(alertDay(completed("2026-10-20")))
    }

    func testStreakAlertIsSkippedOnceEightPmHasPassed() {
        XCTAssertNil(alertDay(completed("2026-11-01"), now: "2026-11-03 20:30"))
    }

    func testStreakAlertUsesTheProfileTimezoneNotTheDevices() {
        var value = completed("2026-11-01")
        value.timezone = "America/New_York"
        value.completions = [completion("2026-11-01", first: "2026-11-01T17:00:00.000Z", timezone: "America/New_York")]
        let alert = JournalReminderPlan.streakAlert(snapshot: value, now: londonDate("2026-11-03 12:00"))
        XCTAssertEqual(alert?.fire, londonDate("2026-11-04 01:00"))
    }

    func testStreakAlertNeverNamesAnInput() {
        assertNamesNoInput(JournalReminderPlan.streakTitle + JournalReminderPlan.streakBody(12))
    }

    private func requestIdentifiers(_ settings: JournalReminderSettings, streakEnabled: Bool) -> [String] {
        JournalReminderPlan.requests(settings, streakEnabled: streakEnabled, snapshot: completed("2026-11-01"),
                                     now: londonDate("2026-11-03 07:00"), calendar: calendar).map(\.identifier)
    }

    func testStreakAlertReplacesAnEveningReminderThatSameDay() {
        let identifiers = requestIdentifiers(evening, streakEnabled: true)
        XCTAssertTrue(identifiers.contains(JournalReminderPlan.streakIdentifier))
        XCTAssertFalse(identifiers.contains("2026-11-03"))
        XCTAssertTrue(identifiers.contains("2026-11-04"))
    }

    func testStreakAlertLeavesAMorningReminderThatSameDay() {
        let identifiers = requestIdentifiers(morning, streakEnabled: true)
        XCTAssertTrue(identifiers.contains(JournalReminderPlan.streakIdentifier))
        XCTAssertTrue(identifiers.contains("2026-11-03"))
    }

    func testTurningTheStreakReminderOffDropsOnlyThatRequest() {
        let identifiers = requestIdentifiers(evening, streakEnabled: false)
        XCTAssertFalse(identifiers.contains(JournalReminderPlan.streakIdentifier))
        XCTAssertTrue(identifiers.contains("2026-11-03"))
    }

    func testSettingsDefaultToOffAtNine() {
        let settings = JournalReminderSettings()
        XCTAssertFalse(settings.enabled)
        XCTAssertEqual(settings.hour, 9)
    }
}

final class JournalDailyListTests: XCTestCase {
    private let day = "2026-11-02"
    private let optIn = setting("opt_in:substances")

    private func sections(_ value: JournalSnapshot) -> JournalDailySections {
        JournalDailyList.sections(value, day: day)
    }

    func testDefaultPinsAreFixedAndInOrder() {
        XCTAssertEqual(sections(snapshot()).pinned.map(\.id), ["mood", "stress", "energy", "worked_late", "screen_in_bed"])
    }

    func testListDoesNotRotateAcrossDates() {
        let first = sections(snapshot())
        let later = JournalDailyList.sections(snapshot(), day: "2026-11-09")
        XCTAssertEqual(first.pinned.map(\.id), later.pinned.map(\.id))
        XCTAssertEqual(first.others.map(\.id), later.others.map(\.id))
    }

    func testYouCanUnpinADefaultAndPinAnything() {
        let result = sections(snapshot(settings: [setting("pin:stress", false), setting("pin:sauna")]))
        XCTAssertEqual(result.pinned.map(\.id), ["mood", "energy", "worked_late", "screen_in_bed", "sauna"])
        XCTAssertTrue(result.others.contains { $0.id == "stress" })
    }

    func testPrivateCategoryIsHiddenUntilTurnedOn() {
        let off = sections(snapshot())
        XCTAssertTrue(off.privatePinned.isEmpty)
        XCTAssertFalse(off.others.contains { $0.id == "caffeine" })
        XCTAssertEqual(sections(snapshot(settings: [optIn])).privatePinned.map(\.id), ["substances"])
        XCTAssertEqual(sections(snapshot(settings: [optIn])).privatePinned.first?.behaviours.map(\.id), ["caffeine"])
    }

    func testTurnedOffPrivateInputLeavesTheListAndOthers() {
        let result = sections(snapshot(settings: [optIn, setting("pin:caffeine", false)]))
        XCTAssertTrue(result.privatePinned.isEmpty)
        XCTAssertFalse(result.others.contains { $0.id == "caffeine" })
        XCTAssertTrue(result.turnedOff.isEmpty)
    }

    func testUnpinnedStandardInputStillMovesToOthers() {
        let result = sections(snapshot(settings: [setting("pin:stress", false)]))
        XCTAssertTrue(result.others.contains { $0.id == "stress" })
    }

    func testAnswersForATurnedOffPrivateInputStayReviewable() {
        let saved = entry("caffeine", day: day)
        let result = sections(snapshot(entries: [saved], settings: [optIn, setting("pin:caffeine", false)]))
        XCTAssertEqual(result.turnedOff.map(\.id), ["caffeine"])
        XCTAssertTrue(result.privatePinned.isEmpty)
    }

    func testCheckInNeverOffersATurnedOffPrivateInput() {
        let value = snapshot(settings: [optIn, setting("pin:caffeine", false), setting("pin:mood", false)])
        XCTAssertFalse(JournalCheckIn.screen(value, day: day).topUp.contains { $0.id == "caffeine" })
    }

    func testAnswersInACategoryThatIsOffStayReviewable() {
        let saved = entry("caffeine", day: day)
        XCTAssertEqual(sections(snapshot(entries: [saved])).turnedOff.map(\.id), ["caffeine"])
        XCTAssertTrue(sections(snapshot()).turnedOff.isEmpty)
        let deleted = entry("caffeine", day: day, deleted: true)
        XCTAssertTrue(sections(snapshot(entries: [deleted])).turnedOff.isEmpty)
    }

    func testAnsweringDoesNotMoveRows() {
        let before = sections(snapshot())
        let entries = (before.pinned + before.others).map { entry($0.id, day: day) }
        let after = sections(snapshot(entries: entries))
        XCTAssertEqual(before.pinned.map(\.id), after.pinned.map(\.id))
        XCTAssertEqual(before.others.map(\.id), after.others.map(\.id))
    }

    func testGoalsAndEarlierUseOrderTheOtherInputs() {
        XCTAssertEqual(sections(snapshot(goals: ["Better sleep"])).others.first?.id, "night_shift")
        let used = sections(snapshot(entries: [entry("travel", day: "2026-11-01")]))
        XCTAssertEqual(used.others.first?.id, "travel")
    }

    func testLoggedCountIgnoresSkippedAndDeleted() {
        let entries = [entry("mood", day: day), entry("travel", day: day, answer: .init(type: "boolean", value: .boolean(false))),
                       entry("stress", day: day, answer: nil, missing: "skipped"), entry("energy", day: day, deleted: true),
                       entry("sauna", day: "2026-11-01")]
        XCTAssertEqual(JournalDailyList.loggedCount(snapshot(entries: entries), day: day), 2)
    }

    func testTargetIsReachedAtFiveAnswers() {
        XCTAssertFalse(JournalDailyList.reachedTarget(0))
        XCTAssertFalse(JournalDailyList.reachedTarget(4))
        XCTAssertTrue(JournalDailyList.reachedTarget(5))
        XCTAssertTrue(JournalDailyList.reachedTarget(7))
    }

    func testWeekEndsTodayAndTitlesAreRelative() {
        let week = JournalDay.week(endingOn: "2026-11-02")
        XCTAssertEqual(week.map(\.id).first, "2026-10-27")
        XCTAssertEqual(week.map(\.id).last, "2026-11-02")
        XCTAssertEqual(week.last?.number, "2")
        XCTAssertEqual(JournalDay.title("2026-11-02", today: "2026-11-02"), "Today")
        XCTAssertEqual(JournalDay.title("2026-11-01", today: "2026-11-02"), "Yesterday")
        XCTAssertNotEqual(JournalDay.title("2026-10-20", today: "2026-11-02"), "Today")
    }
}

final class JournalAnswerUpdateTests: XCTestCase {
    private let yes = JournalAnswerData(type: "boolean", value: .boolean(true))
    private let no = JournalAnswerData(type: "boolean", value: .boolean(false))
    private let time = JournalAnswerData(type: "time", value: .text("14:30"))

    private func update(_ existing: JournalResponseData?, _ answer: JournalAnswerData?,
                        details: [String: JournalAnswerData] = [:], missing: String? = nil) -> JournalResponseData {
        .updating(existing, behaviourId: "caffeine", day: "2026-11-02", catalogueVersion: 1, timezone: "UTC",
                  answer: answer, details: details, missingReason: missing)
    }

    func testChangingAnAnswerKeepsOriginalTimezoneAndRecordingTime() {
        let original = response("caffeine", day: "2026-11-02", answer: yes)
        let updated = update(original, no)
        XCTAssertEqual(updated.timezone, "Europe/London")
        XCTAssertEqual(updated.recordedAt, original.recordedAt)
    }

    func testAnsweringNoClearsDetails() {
        XCTAssertEqual(update(nil, yes, details: ["last_use": time]).details["last_use"]?.value, .text("14:30"))
        XCTAssertTrue(update(nil, no, details: ["last_use": time]).details.isEmpty)
    }

    func testSkippingClearsTheAnswerAndKeepsTheReason() {
        let skipped = update(response("caffeine", day: "2026-11-02", answer: yes), nil, details: ["last_use": time], missing: "skipped")
        XCTAssertNil(skipped.answer)
        XCTAssertTrue(skipped.details.isEmpty)
        XCTAssertEqual(skipped.missingReason, "skipped")
    }

    func testRowsKeepOneMainDetailInline() {
        func field(_ id: String, _ type: String) -> JournalFieldData {
            JournalFieldData(id: id, label: id, inputType: type, minimum: 0, maximum: 10, units: [], ratingLabels: [])
        }
        let caffeine = [field("amount", "quantity"), field("servings", "count"), field("last_use", "time")]
        XCTAssertEqual(JournalDetailPanel.inlineFields(caffeine).map(\.id), ["servings"])
        let alcohol = [field("amount", "quantity"), field("last_use", "time")]
        XCTAssertEqual(JournalDetailPanel.inlineFields(alcohol).map(\.id), ["amount"])
        XCTAssertEqual(JournalDetailPanel.inlineFields([field("severity", "rating")]).map(\.id), ["severity"])
        XCTAssertTrue(JournalDetailPanel.inlineFields([field("last_use", "time")]).isEmpty)
    }

    func testSliderSpecsCoverEveryUnitField() {
        func field(_ units: [String]) -> JournalFieldData {
            JournalFieldData(id: "amount", label: "Amount", inputType: "quantity", minimum: 0, maximum: 100_000, units: units, ratingLabels: [])
        }
        XCTAssertEqual(JournalSliderSpec.spec(behaviour: "alcohol", field: field(["uk_alcohol_unit", "mL_ethanol"]))?.unit, "uk_alcohol_unit")
        XCTAssertEqual(JournalSliderSpec.spec(behaviour: "caffeine", field: field(["mg", "g"]))?.unit, "mg")
        XCTAssertEqual(JournalSliderSpec.spec(behaviour: "sauna", field: field(["s", "min", "h"]))?.unit, "min")
        XCTAssertEqual(JournalSliderSpec.spec(behaviour: "cold_exposure", field: field(["s", "min", "h"]))?.range.upperBound, 30)
    }
}

final class JournalDraftTests: XCTestCase {
    private func field(_ type: String, minimum: Double? = nil, maximum: Double? = nil,
                       units: [String] = []) -> JournalFieldData {
        JournalFieldData(id: "answer", label: "Field", inputType: type, minimum: minimum, maximum: maximum,
                         units: units, ratingLabels: [])
    }

    private func draft(_ field: JournalFieldData, _ text: String, unit: String? = nil) -> JournalFieldDraft {
        var value = JournalFieldDraft(field: field, answer: nil)
        value.text = text
        if let unit { value.unit = unit }
        return value
    }

    func testRatingBoundsAndWholeNumbers() {
        let rating = field("rating", minimum: 1, maximum: 5)
        XCTAssertTrue(draft(rating, "5").valid(for: rating, units: []))
        XCTAssertFalse(draft(rating, "6").valid(for: rating, units: []))
        XCTAssertFalse(draft(rating, "2.5").valid(for: rating, units: []))
    }

    func testQuantityLimitsApplyAfterUnitConversion() {
        let quantity = field("quantity", minimum: 0, maximum: 1000, units: ["mg", "g"])
        XCTAssertTrue(draft(quantity, "1", unit: "g").valid(for: quantity, units: testCatalogue.units))
        XCTAssertFalse(draft(quantity, "2", unit: "g").valid(for: quantity, units: testCatalogue.units))
        XCTAssertTrue(draft(quantity, "2", unit: "mg").valid(for: quantity, units: testCatalogue.units))
    }

    func testDecimalCommaIsAccepted() {
        let quantity = field("quantity", minimum: 0, maximum: 1000, units: ["mg"])
        XCTAssertEqual(draft(quantity, "1,5", unit: "mg").answer(for: quantity)?.value, .number(1.5))
        XCTAssertEqual(draft(quantity, "1.5", unit: "mg").answer(for: quantity)?.value, .number(1.5))
        XCTAssertTrue(draft(quantity, "1,5", unit: "mg").valid(for: quantity, units: testCatalogue.units))
        XCTAssertNil(draft(quantity, "1,5,5", unit: "mg").answer(for: quantity))
    }

    func testTimeFormat() {
        let time = field("time")
        XCTAssertTrue(draft(time, "23:59").valid(for: time, units: []))
        XCTAssertFalse(draft(time, "24:00").valid(for: time, units: []))
        XCTAssertFalse(draft(time, "7:30").valid(for: time, units: []))
    }

    func testZeroAndNoAreAnswersButBlankIsNot() {
        let count = field("count", minimum: 0, maximum: 10)
        XCTAssertEqual(draft(count, "0").answer(for: count)?.value, .number(0))
        XCTAssertNil(draft(count, "").answer(for: count))
        let boolean = field("boolean")
        XCTAssertEqual(draft(boolean, "no").answer(for: boolean)?.value, .boolean(false))
        XCTAssertNil(draft(boolean, "").answer(for: boolean))
    }

    func testFreeTextLimit() {
        let text = field("text")
        XCTAssertTrue(draft(text, String(repeating: "a", count: 2000)).valid(for: text, units: []))
        XCTAssertFalse(draft(text, String(repeating: "a", count: 2001)).valid(for: text, units: []))
        XCTAssertNil(draft(text, "   ").answer(for: text))
    }
}

final class JournalNoteLimitTests: XCTestCase {
    private let note = JournalFieldData(id: "answer", label: "Daily note", inputType: "text", minimum: nil, maximum: nil,
                                        units: [], ratingLabels: [])

    private func valid(_ text: String) -> Bool {
        var draft = JournalFieldDraft(field: note, answer: nil)
        draft.text = text
        return draft.valid(for: note, units: [])
    }

    func testTheLimitCountsWhatTheServerCounts() {
        XCTAssertTrue(valid(String(repeating: "x", count: 2000)))
        XCTAssertFalse(valid(String(repeating: "x", count: 2001)))
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        XCTAssertEqual(family.count, 1)
        XCTAssertEqual(JournalFieldDraft.noteLength(family), 7)
        XCTAssertFalse(valid(String(repeating: family, count: 400)))
    }

    func testTheNoteOnlyMentionsTheLimitNearIt() {
        XCTAssertNil(JournalFieldDraft.noteLimitMessage(""))
        XCTAssertNil(JournalFieldDraft.noteLimitMessage(String(repeating: "x", count: 1799)))
        XCTAssertEqual(JournalFieldDraft.noteLimitMessage(String(repeating: "x", count: 1800)), "200 characters left")
        XCTAssertEqual(JournalFieldDraft.noteLimitMessage(String(repeating: "x", count: 1999)), "1 character left")
        XCTAssertEqual(JournalFieldDraft.noteLimitMessage(String(repeating: "x", count: 2000)), "0 characters left")
        XCTAssertEqual(JournalFieldDraft.noteLimitMessage(String(repeating: "x", count: 2001)), "1 character over the limit")
        XCTAssertEqual(JournalFieldDraft.noteLimitMessage(String(repeating: "x", count: 2010)), "10 characters over the limit")
    }
}

final class JournalAIContextTests: XCTestCase {
    private let note = JournalAnswerData(type: "text", value: .text("Slept badly"))
    private let recording = "opt_in:reflection"

    private func notes(_ consumer: JournalAIConsumer, settings: [JournalSettingData], limit: Int = 5,
                       entries: [JournalEntryData]? = nil) -> [JournalAINote] {
        let saved = entries ?? [entry("daily_note", day: "2026-11-01", answer: note)]
        return JournalAIContext.notes(for: consumer, in: snapshot(entries: saved, settings: settings), limit: limit)
    }

    func testEveryFeatureStartsWithNoAccess() {
        for consumer in JournalAIConsumer.allCases {
            XCTAssertEqual(notes(consumer, settings: []), [])
            XCTAssertEqual(notes(consumer, settings: [setting(recording)]), [])
        }
    }

    func testConsentForOneFeatureNeverOpensTheOther() {
        let brief = [setting(recording), setting(JournalAIConsumer.dailyBrief.consentKey)]
        XCTAssertEqual(notes(.dailyBrief, settings: brief).map(\.text), ["Slept badly"])
        XCTAssertEqual(notes(.coach, settings: brief), [])
        let coach = [setting(recording), setting(JournalAIConsumer.coach.consentKey)]
        XCTAssertEqual(notes(.coach, settings: coach).map(\.text), ["Slept badly"])
        XCTAssertEqual(notes(.dailyBrief, settings: coach), [])
    }

    func testWithdrawingEitherChoiceStopsAccess() {
        let key = JournalAIConsumer.dailyBrief.consentKey
        XCTAssertEqual(notes(.dailyBrief, settings: [setting(recording), setting(key, false)]), [])
        XCTAssertEqual(notes(.dailyBrief, settings: [setting(recording, false), setting(key)]), [])
        XCTAssertEqual(notes(.dailyBrief, settings: [setting(key)]), [])
    }

    func testOnlySavedNotesAreReturnedNewestFirst() {
        let settings = [setting(recording), setting(JournalAIConsumer.dailyBrief.consentKey)]
        let saved = [
            entry("daily_note", day: "2026-10-30", answer: note),
            entry("daily_note", day: "2026-11-01", answer: note),
            entry("daily_note", day: "2026-11-02", deleted: true),
            entry("daily_note", day: "2026-11-03", answer: nil, missing: "skipped"),
            entry("mood", day: "2026-11-01", answer: .init(type: "rating", value: .number(4))),
        ]
        XCTAssertEqual(notes(.dailyBrief, settings: settings, entries: saved).map(\.journalDate),
                       ["2026-11-01", "2026-10-30"])
        XCTAssertEqual(notes(.dailyBrief, settings: settings, limit: 1, entries: saved).map(\.journalDate),
                       ["2026-11-01"])
    }

    func testAnUnknownCatalogueFailsClosed() {
        var unknown = snapshot(entries: [entry("daily_note", day: "2026-11-01", answer: note)],
                               settings: [setting(recording), setting(JournalAIConsumer.coach.consentKey)])
        unknown.catalogue = nil
        XCTAssertEqual(JournalAIContext.notes(for: .coach, in: unknown, limit: 5), [])
    }
}

final class DailyBriefCacheTests: XCTestCase {
    private let owner = "brief-cache-owner"

    override func tearDown() {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains("brief-cache-") {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    func testTheLastBriefIsOnlyShownToItsOwnAccount() async throws {
        let now = Date()
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let json = """
        {"snapshot": {"user_id": "\(owner)", "date": "\(formatter.string(from: now))", "scores": {}},
         "metric_summaries": {}, "recent_workouts": [], "sync_status": []}
        """
        let bundle = try JSONDecoder().decode(DashboardBundle.self, from: Data(json.utf8))
        let provider = DailyInsightProvider()
        let brief = await provider.dailyBrief(for: bundle, now: now)
        XCTAssertNotNil(brief)
        XCTAssertEqual(provider.cachedDailyBriefForCurrentSlot(userID: owner, now: now), brief)
        XCTAssertNil(provider.cachedDailyBriefForCurrentSlot(userID: "brief-cache-other", now: now))
    }
}

final class JournalCodingTests: XCTestCase {
    func testNewerComparesInstantsThenMutationIds() {
        XCTAssertTrue(JournalCoding.newer("2026-11-02T08:00:01Z", "a", than: "2026-11-02T08:00:00Z", "b"))
        XCTAssertTrue(JournalCoding.newer("2026-11-02T08:00:00.000Z", "b", than: "2026-11-02T08:00:00Z", "a"))
        XCTAssertFalse(JournalCoding.newer("2026-11-02T08:00:00Z", "a", than: "2026-11-02T08:00:00Z", "b"))
    }

    func testServerTimestampFormatsParse() {
        XCTAssertNotEqual(JournalCoding.instant("2026-10-28T12:00:00.123000+00:00"), .distantPast)
        XCTAssertNotEqual(JournalCoding.instant("2026-10-28T12:00:00+00:00"), .distantPast)
    }

    func testDayFollowsProfileTimezoneAcrossDST() {
        let instant = JournalCoding.instant("2026-10-25T00:30:00Z")
        XCTAssertEqual(JournalCoding.day(instant, timezone: "America/New_York"), "2026-10-24")
        XCTAssertEqual(JournalCoding.day(instant, timezone: "Europe/London"), "2026-10-25")
    }

    private func reference(_ format: String, _ zone: TimeZone?) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = format
        return formatter
    }

    func testDaysMatchTheSystemFormatterAroundMidnightAndClockChanges() throws {
        for name in ["Europe/London", "America/New_York", "America/St_Johns", "Australia/Lord_Howe", "Asia/Kathmandu",
                     "Pacific/Kiritimati", "Pacific/Apia", "Africa/Casablanca", "UTC"] {
            let zone = try XCTUnwrap(TimeZone(identifier: name))
            let expected = reference("yyyy-MM-dd", zone)
            var moment = Date(timeIntervalSince1970: 1_700_000_000)
            for _ in 0..<6 {
                moment = zone.nextDaylightSavingTimeTransition(after: moment) ?? moment.addingTimeInterval(97 * 86400)
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = zone
                for base in [moment, calendar.startOfDay(for: moment)] {
                    for offset in [-86400, -3600, -0.6, -0.0006, -0.0004, 0, 0.4, 3600, 86400] {
                        let date = base.addingTimeInterval(offset)
                        XCTAssertEqual(JournalCoding.day(date, timezone: name), expected.string(from: date), "\(name) \(date)")
                    }
                }
            }
        }
    }

    func testDayArithmeticMatchesTheSystemFormatter() {
        let expected = reference("yyyy-MM-dd", .gmt)
        for number in stride(from: 10_000, to: 40_000, by: 13) {
            let date = Date(timeIntervalSince1970: Double(number) * 86400)
            let day = expected.string(from: date)
            XCTAssertEqual(JournalDay.date(day), date)
            XCTAssertEqual(JournalDay.next(day), expected.string(from: date.addingTimeInterval(86400)))
            XCTAssertEqual(JournalDay.previous(day), expected.string(from: date.addingTimeInterval(-86400)))
        }
    }

    func testUnusualDaysAndTimestampsKeepTheSystemResult() {
        let days = reference("yyyy-MM-dd", .gmt)
        for day in ["", "nonsense", "2026-13-01", "2026-02-30", "2026-1-2", "2026/01/02", " 2026-01-02", "1500-01-01"] {
            XCTAssertEqual(JournalDay.date(day), days.date(from: day) ?? .distantPast, day)
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        for stamp in ["", "2026-11-02", "2026-11-02T08:00:00", "2026-11-02T08:00:00Z", "2026-11-02T08:00:00.1Z",
                      "2026-11-02T08:00:00.123999Z", "2026-11-02T08:00:00.123456+00:00", "2026-11-02T08:00:00+05:30",
                      "2026-11-02T24:00:00Z", "2026-11-02T08:00:60Z", "2026-02-30T08:00:00Z", "2026-11-02T08:00:00.Z"] {
            XCTAssertEqual(JournalCoding.instant(stamp),
                           fractional.date(from: stamp) ?? whole.date(from: stamp) ?? .distantPast, stamp)
        }
    }

    func testEditsWithinTheSameMillisecondFallBackToTheMutationId() {
        XCTAssertTrue(JournalCoding.newer("2026-11-02T08:00:00.123900Z", "b", than: "2026-11-02T08:00:00.123Z", "a"))
        XCTAssertFalse(JournalCoding.newer("2026-11-02T08:00:00.123900Z", "a", than: "2026-11-02T08:00:00.123Z", "b"))
        XCTAssertTrue(JournalCoding.newer("2026-11-02T08:00:00.124Z", "a", than: "2026-11-02T08:00:00.123999Z", "b"))
    }

    private func object(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    func testTheJournalFileMatchesTheStandardCoding() throws {
        var value = snapshot(settings: [setting("opt_in:substances")], goals: ["Better \"sleep\", } more"])
        let answers: [JournalAnswerData] = [
            .init(type: "boolean", value: .boolean(false)), .init(type: "rating", value: .number(4)),
            .init(type: "quantity", value: .number(0.1), unit: "mg"), .init(type: "quantity", value: .number(1e-7), unit: "g"),
            .init(type: "text", value: .text("Line\none\t\"two\" \\ / \u{7} é 👩‍👧")), .init(type: "text", value: .text("")),
        ]
        value.entries = answers.enumerated().map { entry("item_\($0)", day: "2026-11-02", answer: $1) }
        value.entries[0].response?.details = ["last_use": .init(type: "time", value: .text("14:30"))]
        value.entries[1].response?.observedAt = "2026-11-02T07:00:00Z"
        value.entries[2].pending = true
        value.entries += [entry("gone", day: "2026-11-01", deleted: true),
                          entry("skipped", day: "2026-11-01", answer: nil, missing: "skipped")]
        value.completions = [completion("2026-11-01"), completion("2026-11-02", completed: false, pending: true)]

        let standard = try JournalCoding.encoder().encode(value)
        let file = try JournalFile.encode(value)
        XCTAssertEqual(try object(file), try object(standard))
        for data in [standard, file] {
            XCTAssertEqual(try object(JournalCoding.encoder().encode(JournalFile.decode(data))), try object(standard))
        }
        XCTAssertThrowsError(try JournalFile.decode(file.dropLast()))
        XCTAssertThrowsError(try JournalFile.decode(file + Data("}".utf8)))
    }

    func testAnUnstorableNumberIsStillAnError() {
        let value = snapshot(entries: [entry("mood", day: "2026-11-02", answer: .init(type: "rating", value: .number(.nan)))])
        XCTAssertThrowsError(try JournalFile.encode(value))
    }

    func testSnakeCaseDetailKeysSurviveARoundTrip() throws {
        var value = response("caffeine", day: "2026-11-02", answer: .init(type: "boolean", value: .boolean(true)))
        value.details = ["last_use": .init(type: "time", value: .text("14:30"))]
        let data = try JournalCoding.encoder().encode(value)
        let decoded = try JournalCoding.decoder().decode(JournalResponseData.self, from: data)
        XCTAssertEqual(decoded.details["last_use"]?.value, .text("14:30"))
    }
}

@MainActor
final class FakeJournalServer {
    var requests: [URLRequest] = []
    var catalogue = testCatalogue
    var pageChanges: [[String: Any]] = []
    var pageCursor = 0
    var syncError: Error?
    var catalogueError: Error?
    var pullError: Error?
    var extraPageFields: [String: Any] = [:]
    var duringUpload: (() -> Void)?
    var rejectsFutureChanges = false
    var rejectedUploads = 0

    var paths: [String] { requests.compactMap { $0.url?.path } }

    func handle(_ request: URLRequest) async throws -> Data {
        requests.append(request)
        let path = request.url?.path ?? ""
        if path.hasSuffix("/journal/catalogue") {
            if let catalogueError { throw catalogueError }
            return try JournalCoding.encoder().encode(catalogue)
        }
        if path.hasSuffix("/journal/changes") {
            if let pullError { throw pullError }
            var page: [String: Any] = ["changes": pageChanges, "cursor": pageCursor, "has_more": false,
                                       "timezone": "Europe/London", "today": "2026-11-02", "goals": [],
                                       "analysis_revision": 0]
            page.merge(extraPageFields) { $1 }
            pageChanges = []
            return try JSONSerialization.data(withJSONObject: page)
        }
        if let syncError { throw syncError }
        let change = duringUpload
        duringUpload = nil
        change?()
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        let entries = (body["entries"] as? [[String: Any]] ?? []).map { $0.merging(["kind": "entry"]) { $1 } }
        let settings = (body["preferences"] as? [[String: Any]] ?? []).map { $0.merging(["kind": "preference"]) { $1 } }
        let completions = (body["completions"] as? [[String: Any]] ?? []).map { $0.merging(["kind": "completion"]) { $1 } }
        let changes = entries + settings + completions
        guard rejectsFutureChanges else {
            return try JSONSerialization.data(withJSONObject: ["acknowledgements": changes])
        }
        let accepted = changes.filter { change in
            ["edited_at", "first_completed_at"].compactMap { change[$0] as? String }
                .allSatisfy { JournalCoding.instant($0) < Date().addingTimeInterval(300) }
        }
        guard accepted.count < changes.count else {
            return try JSONSerialization.data(withJSONObject: ["acknowledgements": changes])
        }
        rejectedUploads += 1
        pageChanges = accepted
        throw HTTPResponseError(statusCode: 422, code: "clock_ahead")
    }
}

@MainActor
final class JournalStoreTests: XCTestCase {
    private static let savedDay = "2026-11-02"
    private let day = savedDay
    private var directory: URL!
    private var fileURL: URL { directory.appendingPathComponent("journal.json") }
    private let server = FakeJournalServer()
    private var stores: [JournalStore] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        stores.forEach { $0.stop() }
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore() -> JournalStore {
        let server = server
        let store = JournalStore(authStore: .signedOut, userID: "test", fileURL: fileURL,
                                 perform: { try await server.handle($0) })
        stores.append(store)
        return store
    }

    private func syncedStore() async -> JournalStore {
        let store = makeStore()
        await store.synchronize()
        return store
    }

    private func answer(_ id: String = "worked_late", value: Bool = true) -> JournalResponseData {
        response(id, day: day, answer: .init(type: "boolean", value: .boolean(value)))
    }

    func testFirstSyncDownloadsCatalogueAndTimezone() async {
        let store = await syncedStore()
        XCTAssertEqual(store.snapshot.catalogue?.version, 1)
        XCTAssertEqual(store.timezone, "Europe/London")
        XCTAssertNil(store.message)
    }

    func testSaveSurvivesRestartWhileOffline() async {
        let store = await syncedStore()
        server.pullError = URLError(.notConnectedToInternet)
        XCTAssertTrue(store.save(answer()))
        await store.synchronize()
        XCTAssertEqual(store.pendingCount, 1)
        XCTAssertNotNil(store.message)

        let restarted = makeStore()
        XCTAssertEqual(restarted.workedLate, .boolean(true))
        XCTAssertEqual(restarted.pendingCount, 1)
    }

    func testAcknowledgementClearsTheQueue() async {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer()))
        await store.synchronize()
        XCTAssertEqual(store.pendingCount, 0)
        XCTAssertNil(store.message)
        XCTAssertTrue(server.paths.contains { $0.hasSuffix("/journal/sync") })
    }

    func testDeleteKeepsATombstone() async {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer()))
        XCTAssertTrue(store.delete("worked_late", day: day))
        XCTAssertNil(store.entry("worked_late", day: day))
        XCTAssertEqual(store.snapshot.entries.filter(\.deleted).count, 1)
    }

    private func remoteChange(_ id: String, value: Bool, stamp: String, mutation: String, revision: Int) throws -> [String: Any] {
        let data = try JournalCoding.encoder().encode(JournalEntryWrite(entry(
            id, day: day, answer: .init(type: "boolean", value: .boolean(value)), stamp: stamp, mutation: mutation)))
        var change = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        change["kind"] = "entry"
        change["revision"] = revision
        return change
    }

    func testNewerRemoteEditWinsAndOlderRemoteEditLoses() async throws {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer(value: true)))
        server.syncError = URLError(.notConnectedToInternet)

        server.pageChanges = [try remoteChange("worked_late", value: false, stamp: "2020-01-01T00:00:00.000Z", mutation: "a", revision: 1)]
        server.pageCursor = 1
        await store.synchronize()
        XCTAssertEqual(store.workedLate, .boolean(true))

        server.pageChanges = [try remoteChange("worked_late", value: false, stamp: "2099-01-01T00:00:00.000Z", mutation: "b", revision: 2)]
        server.pageCursor = 2
        await store.synchronize()
        XCTAssertEqual(store.workedLate, .boolean(false))
        XCTAssertEqual(store.pendingCount, 0)
    }

    func testPrivateChangesStayOnDeviceAndDoNotBlockOthers() async {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer("caffeine")))
        XCTAssertTrue(store.save(answer("worked_late")))
        await store.synchronize()
        XCTAssertEqual(store.entry("worked_late", day: day)?.pending, false)
        XCTAssertEqual(store.entry("caffeine", day: day)?.pending, true)
        XCTAssertNotNil(store.message)
    }

    func testClockErrorIsActionableAndKeepsTheEntryQueued() async {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer()))
        server.syncError = HTTPResponseError(statusCode: 422, code: "clock_ahead")
        await store.synchronize()
        XCTAssertTrue(store.message?.contains("clock") == true)
        XCTAssertEqual(store.pendingCount, 1)

        server.syncError = nil
        await store.synchronize()
        XCTAssertNil(store.message)
        XCTAssertEqual(store.pendingCount, 0)
    }

    private func storeWithChangesFrom(_ stamp: String) throws -> JournalStore {
        var late = entry("sauna", day: day, stamp: stamp)
        late.response?.recordedAt = stamp
        late.pending = true
        var pin = setting("pin:worked_late")
        pin.editedAt = stamp
        pin.pending = true
        let saved = snapshot(entries: [late], settings: [pin], completions: [completion(day, first: stamp, pending: true)])
        try JournalFile.encode(saved).write(to: fileURL)
        return makeStore()
    }

    func testChangesDatedAheadSyncOnceTheClockIsRight() async throws {
        server.rejectsFutureChanges = true
        let store = try storeWithChangesFrom("2099-01-01T00:00:00.000Z")
        XCTAssertTrue(store.save(answer()))

        await store.synchronize()

        XCTAssertEqual(store.pendingCount, 0)
        XCTAssertNil(store.message)
        XCTAssertEqual(uploads, 2)
        XCTAssertEqual(store.entry("sauna", day: day)?.response?.answer?.value, .boolean(true))
        XCTAssertTrue(store.enabled("pin:worked_late"))
        let stamps = store.snapshot.entries.flatMap { [$0.editedAt, $0.response?.recordedAt ?? ""] }
            + store.snapshot.preferences.map(\.editedAt)
            + store.snapshot.completions.flatMap { [$0.editedAt, $0.firstCompletedAt] }
        XCTAssertTrue(stamps.allSatisfy { JournalCoding.instant($0) < Date().addingTimeInterval(1) }, "\(stamps)")
    }

    func testAnAnswerChangedDuringARejectedUploadStillSyncs() async throws {
        server.rejectsFutureChanges = true
        let store = try storeWithChangesFrom("2099-01-01T00:00:00.000Z")
        server.duringUpload = {
            XCTAssertTrue(store.save(self.answer("sauna", value: false)))
        }
        await store.synchronize()

        XCTAssertEqual(server.rejectedUploads, 2)
        XCTAssertEqual(store.pendingCount, 0)
        XCTAssertNil(store.message)
        XCTAssertEqual(store.entry("sauna", day: day)?.response?.answer?.value, .boolean(false))
    }

    func testAChangeDatedAheadDoesNotDateOtherAnswersAhead() throws {
        let store = try storeWithChangesFrom("2099-01-01T00:00:00.000Z")

        XCTAssertTrue(store.save(answer()))
        store.set("pin:sauna", value: true)

        for stamp in [store.entry("worked_late", day: day)?.editedAt,
                      store.snapshot.preferences.first { $0.key == "pin:sauna" }?.editedAt] {
            XCTAssertLessThan(JournalCoding.instant(try XCTUnwrap(stamp)), Date().addingTimeInterval(1))
        }
        XCTAssertTrue(store.save(answer("sauna", value: false)))
        let replaced = try XCTUnwrap(store.entry("sauna", day: day)?.editedAt)
        XCTAssertEqual(replaced, "2099-01-01T00:00:00.001Z", "An edit still has to win over the one it replaces")
    }

    func testOtherFailuresKeepTheirMessages() {
        XCTAssertTrue(JournalStore.failureMessage(for: HTTPResponseError(statusCode: 422, code: nil)).contains("attention"))
        XCTAssertTrue(JournalStore.failureMessage(for: URLError(.notConnectedToInternet)).contains("offline"))
    }

    private func backdateFile() throws -> Date {
        let past = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: fileURL.path)
        return past
    }

    private func modified() throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date
    }

    func testIdleSyncMakesOnePullAndLeavesTheFileAlone() async throws {
        let store = await syncedStore()
        let past = try backdateFile()
        server.requests = []
        await store.synchronize()
        XCTAssertEqual(pulls, 1)
        XCTAssertEqual(server.paths.count, 1)
        XCTAssertEqual(try modified(), past)
    }

    func testProfileChangesAreStillPersisted() async throws {
        let store = await syncedStore()
        let past = try backdateFile()
        server.extraPageFields = ["timezone": "America/New_York"]
        await store.synchronize()
        XCTAssertEqual(store.timezone, "America/New_York")
        XCTAssertNotEqual(try modified(), past)
    }

    func testPushPullsAgainToAdvanceTheCursor() async {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer()))
        server.requests = []
        await store.synchronize()
        XCTAssertEqual(pulls, 2)
        XCTAssertEqual(uploads, 1)
    }

    func testNeedsRetryOnlyWhenThereIsSomethingToRetry() async {
        let store = makeStore()
        XCTAssertTrue(store.needsRetry)
        await store.synchronize()
        XCTAssertFalse(store.needsRetry)

        XCTAssertTrue(store.save(answer("caffeine")))
        await store.synchronize()
        XCTAssertFalse(store.needsRetry, "Private changes wait for category access, not the timer")

        XCTAssertTrue(store.save(answer()))
        XCTAssertTrue(store.needsRetry)
        server.pullError = URLError(.notConnectedToInternet)
        await store.synchronize()
        XCTAssertTrue(store.needsRetry)
        server.pullError = nil
        await store.synchronize()
        XCTAssertFalse(store.needsRetry)
    }

    private var catalogueRequests: [URLRequest] {
        server.requests.filter { $0.url?.path.hasSuffix("/journal/catalogue") == true }
    }

    func testNewerCatalogueIsDownloadedOnceAndKeepsAnswers() async {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer()))
        server.requests = []
        server.extraPageFields = ["catalogue_version": 2]
        server.catalogue = JournalCatalogueData(
            version: 2, schemaVersion: 1, categories: testCatalogue.categories,
            behaviours: testCatalogue.behaviours + [behaviour("hydration")], units: testCatalogue.units)
        await store.synchronize()
        XCTAssertEqual(store.snapshot.catalogue?.version, 2)
        XCTAssertTrue(store.snapshot.catalogue?.behaviours.contains { $0.id == "hydration" } == true)
        XCTAssertEqual(catalogueRequests.count, 1)
        XCTAssertEqual(catalogueRequests.first?.url?.query, "version=2")
        XCTAssertNotNil(store.entry("worked_late", day: day))

        server.requests = []
        await store.synchronize()
        XCTAssertTrue(catalogueRequests.isEmpty)
    }

    func testMatchingOrMissingCatalogueVersionDoesNotDownload() async {
        let store = await syncedStore()
        server.requests = []
        server.extraPageFields = ["catalogue_version": 1]
        await store.synchronize()
        XCTAssertTrue(catalogueRequests.isEmpty)
    }

    func testCatalogueFailureKeepsTheCachedCatalogue() async {
        let store = await syncedStore()
        server.extraPageFields = ["catalogue_version": 2]
        server.catalogueError = URLError(.notConnectedToInternet)
        await store.synchronize()
        XCTAssertEqual(store.snapshot.catalogue?.version, 1)
        XCTAssertTrue(store.needsRetry)
    }

    func testTurningACategoryBackOnRemembersTurnedOffInputs() async {
        let store = await syncedStore()
        store.setCategory("substances", enabled: true)
        let caffeine = testCatalogue.behaviours.first { $0.id == "caffeine" }!
        XCTAssertTrue(store.isPinned(caffeine))

        store.set("pin:caffeine", value: false)
        XCTAssertFalse(store.isPinned(caffeine))
        store.setCategory("substances", enabled: false)
        XCTAssertFalse(store.isPinned(caffeine))
        store.setCategory("substances", enabled: true)
        XCTAssertFalse(store.isPinned(caffeine))
        store.set("pin:caffeine", value: true)
        XCTAssertTrue(store.isPinned(caffeine))
    }

    func testRowAnswersSaveAndClear() async {
        let store = await syncedStore()
        let item = testCatalogue.behaviours.first { $0.id == "worked_late" }!
        XCTAssertTrue(store.answer(item, day: day, answer: .init(type: "boolean", value: .boolean(true))))
        XCTAssertEqual(store.workedLate, .boolean(true))
        XCTAssertTrue(store.delete("worked_late", day: day))
        XCTAssertNil(store.entry("worked_late", day: day))
    }

    private var pulls: Int { server.paths.filter { $0.hasSuffix("/journal/changes") }.count }
    private var uploads: Int { server.paths.filter { $0.hasSuffix("/journal/sync") }.count }

    func testEditDuringUploadIsKeptAndSent() async {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer(value: true)))
        server.requests = []
        server.duringUpload = { XCTAssertTrue(store.save(self.answer(value: false))) }
        await store.synchronize()
        XCTAssertEqual(store.workedLate, .boolean(false))
        XCTAssertEqual(store.pendingCount, 0)
        XCTAssertEqual(uploads, 2)
    }

    func testDeleteDuringUploadIsKeptAndSent() async {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer()))
        server.requests = []
        server.duringUpload = { XCTAssertTrue(store.delete("worked_late", day: self.day)) }
        await store.synchronize()
        XCTAssertNil(store.entry("worked_late", day: day))
        XCTAssertEqual(store.snapshot.entries.filter(\.deleted).count, 1)
        XCTAssertEqual(store.pendingCount, 0)
        XCTAssertEqual(uploads, 2)
    }

    private func answerFive(_ store: JournalStore, day: String = JournalStoreTests.savedDay) {
        for id in ["mood", "stress", "energy", "worked_late", "screen_in_bed"] {
            XCTAssertTrue(store.save(response(id, day: day, answer: .init(type: "boolean", value: .boolean(false)))))
        }
    }

    func testCompletingNeedsFiveAnswersAndNoCountsAsAnAnswer() async {
        let store = await syncedStore()
        XCTAssertFalse(store.complete(day: day))
        answerFive(store)
        XCTAssertTrue(store.complete(day: day))
        XCTAssertEqual(store.completion(day: day)?.completed, true)
        XCTAssertEqual(store.completion(day: day)?.timezone, "Europe/London")
    }

    func testSkippedAnswersDoNotCountTowardCompletion() async {
        let store = await syncedStore()
        for id in ["mood", "stress", "energy", "worked_late", "screen_in_bed"] {
            XCTAssertTrue(store.save(response(id, day: day, answer: nil, missing: "skipped")))
        }
        XCTAssertFalse(store.complete(day: day))
    }

    func testDroppingBelowFiveWithdrawsCompletionButKeepsTheFirstTime() async {
        let store = await syncedStore()
        answerFive(store)
        XCTAssertTrue(store.complete(day: day))
        let first = store.completion(day: day)?.firstCompletedAt
        XCTAssertTrue(store.delete("mood", day: day))
        XCTAssertEqual(store.completion(day: day)?.completed, false)
        XCTAssertEqual(store.completion(day: day)?.firstCompletedAt, first)
        XCTAssertTrue(store.save(response("mood", day: day, answer: .init(type: "boolean", value: .boolean(true)))))
        XCTAssertEqual(store.completion(day: day)?.completed, false)
        XCTAssertTrue(store.complete(day: day))
        XCTAssertEqual(store.completion(day: day)?.completed, true)
        XCTAssertEqual(store.completion(day: day)?.firstCompletedAt, first)
    }

    func testEditsThatKeepFiveLeaveCompletionAlone() async {
        let store = await syncedStore()
        answerFive(store)
        XCTAssertTrue(store.complete(day: day))
        let mutation = store.completion(day: day)?.mutationId
        XCTAssertTrue(store.save(response("mood", day: day, answer: .init(type: "boolean", value: .boolean(true)))))
        XCTAssertEqual(store.completion(day: day)?.mutationId, mutation)
    }

    func testCompletionSurvivesRestartAndUploadsOffline() async {
        let store = await syncedStore()
        answerFive(store)
        server.syncError = URLError(.notConnectedToInternet)
        XCTAssertTrue(store.complete(day: day))
        await store.synchronize()
        XCTAssertTrue(store.needsRetry)
        let restarted = makeStore()
        XCTAssertEqual(restarted.completion(day: day)?.pending, true)
        server.syncError = nil
        server.requests = []
        await restarted.synchronize()
        XCTAssertEqual(restarted.pendingCount, 0)
        XCTAssertEqual(restarted.completion(day: day)?.pending, false)
        XCTAssertTrue(server.paths.contains { $0.hasSuffix("journal/sync") })
    }

    func testStreakCreditSurvivesWithdrawalAndOfflineRestart() async {
        let store = await syncedStore()
        let day = store.today
        answerFive(store, day: day)
        XCTAssertTrue(store.complete(day: day))
        XCTAssertTrue(store.delete("mood", day: day))
        let restored = makeStore()
        restored.restore()
        XCTAssertEqual(restored.completion(day: day)?.completed, false)
        XCTAssertEqual(JournalStreak(restored.snapshot.completions, today: day).current, 1)
    }

    func testRemoteCompletionsMergeAndKeepTheEarliestFirstCompletion() async {
        let store = await syncedStore()
        answerFive(store)
        XCTAssertTrue(store.complete(day: day))
        await store.synchronize()
        let local = store.completion(day: day)
        server.pageChanges = [["kind": "completion", "journal_date": "2026-11-02", "completed": false,
                               "first_completed_at": "2020-01-01T08:00:00Z", "timezone": "Asia/Tokyo",
                               "edited_at": "2020-01-01T08:00:00Z",
                               "mutation_id": "00000000-0000-4000-8000-000000000001", "revision": 9]]
        server.pageCursor = 9
        await store.synchronize()
        XCTAssertEqual(store.completion(day: day)?.completed, true)
        XCTAssertEqual(store.completion(day: day)?.mutationId, local?.mutationId)
        XCTAssertEqual(store.completion(day: day)?.firstCompletedAt, "2020-01-01T08:00:00Z")
        XCTAssertEqual(store.completion(day: day)?.timezone, "Asia/Tokyo")
    }

    func testFilesSavedBeforeCompletionsStillOpen() throws {
        var old = snapshot()
        old.entries = [entry("mood", day: day)]
        let data = try JournalCoding.encoder().encode(old)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "completions")
        try JSONSerialization.data(withJSONObject: object).write(to: fileURL)
        let store = makeStore()
        XCTAssertFalse(store.storageBlocked)
        XCTAssertEqual(store.snapshot.entries.count, 1)
        XCTAssertTrue(store.snapshot.completions.isEmpty)
    }

    func testPendingCompletionsAreIncludedInExports() throws {
        var saved = snapshot()
        saved.completions = [completion("2026-11-02", pending: true), completion("2026-11-01")]
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Journal", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let userID = UUID().uuidString
        let file = url.appendingPathComponent("\(userID).json")
        try JournalCoding.encoder().encode(saved).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(try JournalStore.pendingExport(userID: userID).completions.map(\.journalDate), ["2026-11-02"])
    }

    func testAFailedWriteIsReportedAndKeepsTheLastSavedAnswers() async throws {
        let store = await syncedStore()
        XCTAssertTrue(store.save(answer(value: true)))
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        XCTAssertFalse(store.save(answer(value: false)))
        XCTAssertTrue(store.message?.contains("Couldn’t save") == true)
        XCTAssertEqual(store.workedLate, .boolean(true))
    }

    func testDerivedValuesFollowEverySave() async {
        let store = await syncedStore()
        let day = store.today
        XCTAssertEqual(store.dayIndex.answerCount(day), 0)
        XCTAssertEqual(store.streakSummary(onboardedAt: nil).count, 0)
        XCTAssertTrue(store.sections(day: day).pinned.contains { $0.id == "stress" })
        answerFive(store, day: day)
        XCTAssertEqual(store.dayIndex.answerCount(day), 5)
        XCTAssertTrue(store.complete(day: day))
        XCTAssertEqual(store.streakSummary(onboardedAt: nil), JournalStreakSummary(store.snapshot, today: day))
        XCTAssertEqual(store.streakSummary(onboardedAt: nil).count, 1)
        XCTAssertEqual(store.streakSummary(onboardedAt: Date()), JournalStreakSummary(store.snapshot, today: day, onboardedAt: Date()))
        store.set("pin:stress", value: false)
        XCTAssertFalse(store.sections(day: day).pinned.contains { $0.id == "stress" })
        XCTAssertNotNil(store.entry("mood", day: day))
        XCTAssertTrue(store.delete("mood", day: day))
        XCTAssertNil(store.entry("mood", day: day))
    }

    func testAnswersSavedWhileAPageIsMergedAreKept() async throws {
        let store = await syncedStore()
        server.pageChanges = try (0..<400).map {
            try remoteChange("item_\($0)", value: true, stamp: "2026-11-01T00:00:00.000Z", mutation: "m\($0)", revision: $0)
        }
        server.pageCursor = 400
        let sync = Task { await store.synchronize() }
        for round in 0..<40 {
            XCTAssertTrue(store.save(answer(value: round % 2 == 0)))
            await Task.yield()
        }
        await sync.value
        await store.synchronize()
        XCTAssertEqual(store.snapshot.entries.count, 401)
        XCTAssertEqual(store.workedLate, .boolean(false))
        XCTAssertEqual(makeStore().snapshot.entries.count, 401)
    }

    func testCorruptFileIsPreservedAndBlocksWrites() async throws {
        let corrupt = Data("not json".utf8)
        try corrupt.write(to: fileURL)
        let store = makeStore()
        XCTAssertTrue(store.storageBlocked)
        XCTAssertFalse(store.save(answer()))
        await store.synchronize()
        XCTAssertEqual(try Data(contentsOf: fileURL), corrupt)
    }
}

private extension JournalStore {
    var workedLate: JournalScalar? { entry("worked_late", day: "2026-11-02")?.response?.answer?.value }
}
