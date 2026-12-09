import Foundation
import Testing
@testable import F1Live

@Test func sessionStateBoundaries() {
    let start = fixtureDate(10_000)
    let session = RaceSession(key: "race", shortName: "RACE", name: "Race", group: "Race", startAt: start, endAt: start.addingTimeInterval(100), dateOnly: false, exactEnd: true, sessionKey: 42)

    #expect(session.state(at: start.addingTimeInterval(-3_601)) == .upcoming)
    #expect(session.state(at: start.addingTimeInterval(-60)) == .soon)
    #expect(session.state(at: start) == .live)
    #expect(session.state(at: start.addingTimeInterval(100)) == .done)
}

@Test func currentRaceStaysVisibleForThirtyMinutes() {
    let race = makeRace(start: fixtureDate(10_000))
    let finish = race.raceSession!.endAt
    #expect(F1API.currentRaceIndex(in: [race], at: finish.addingTimeInterval(30 * .minute - 1)) == 0)
    #expect(F1API.currentRaceIndex(in: [race], at: finish.addingTimeInterval(30 * .minute)) == -1)
}

@Test func raceRecapUsesTheActualFinish() {
    var race = makeRace(start: fixtureDate(10_000))
    race.sessions[0].sessionKey = 42
    for duration in [60.0 * .minute, 4.0 * .hour] {
        let finish = race.raceStartAt.addingTimeInterval(duration)
        let completed = [42: finish]
        #expect(F1API.currentRaceIndex(in: [race], at: finish.addingTimeInterval(30 * .minute - 1), completedSessions: completed) == 0)
        #expect(F1API.currentRaceIndex(in: [race], at: finish.addingTimeInterval(30 * .minute), completedSessions: completed) == -1)
    }
}

@Test func openF1RefinementAddsExactEndAndSessionKey() {
    let race = makeRace(start: fixtureDate(10_000))
    let exactStart = race.raceStartAt.addingTimeInterval(120)
    let live = OpenF1Session(sessionKey: 99, meetingKey: 10, type: "Race", name: "Race", startAt: exactStart, endAt: exactStart.addingTimeInterval(7_200))
    let refined = F1API.refine(race, with: [live])

    #expect(refined.raceSession?.sessionKey == 99)
    #expect(refined.raceSession?.startAt == exactStart)
    #expect(refined.raceSession?.exactEnd == true)
    #expect(refined.meetingKey == 10)
}

@Test func liveStateRejectsOlderRows() {
    let newer = fixtureDate(20_000)
    let older = fixtureDate(10_000)
    var state = LiveTimingState()
    state.merge(LiveBatch(positions: [TimedPosition(driverNumber: 1, position: 2, at: newer)], intervals: [], drivers: nil, pits: nil, currentLap: nil, raceControl: nil), polledAt: newer)
    state.merge(LiveBatch(positions: [TimedPosition(driverNumber: 1, position: 8, at: older)], intervals: [], drivers: nil, pits: nil, currentLap: nil, raceControl: nil), polledAt: newer)

    #expect(state.rows.first?.position == 2)
}

@Test func gapFormatting() {
    #expect(LiveTimingState.gapText(nil, leader: true) == "LEADER")
    #expect(LiveTimingState.gapText("1.2", leader: false) == "+1.200")
    #expect(LiveTimingState.gapText("1 LAP", leader: false) == "1 LAP")
    #expect(LiveTimingState.gapText(nil, leader: false) == "—")
}

@Test func knownCircuitMap() {
    #expect(CircuitMaps.filename(for: makeRace(start: fixtureDate(10_000))) == "monza-7.svg")
}

@Test func compactCountdownIncludesHours() {
    let start = fixtureDate(10_000)
    #expect(F1Formatting.countdown(to: start.addingTimeInterval(.day + 3 * .hour), from: start, compact: true) == "1d 3h")
}

@Test func dateOnlyCountdownFollowsTheLocalDay() {
    let formatter = ISO8601DateFormatter()
    let scheduledDay = formatter.date(from: "2027-03-12T00:00:00Z")!
    let timeZone = TimeZone(identifier: "America/Chicago")!
    for (now, days) in [("2027-03-12T05:59:59Z", 1), ("2027-03-12T06:00:00Z", 0), ("2027-03-13T06:00:00Z", -1)] {
        #expect(F1Formatting.daysUntil(scheduledDay, from: formatter.date(from: now)!, timeZone: timeZone) == days)
    }
}

@Test func localSessionTimeUsesTheSelectedHourCycle() {
    let start = ISO8601DateFormatter().date(from: "2027-02-24T04:00:00Z")!
    let locale = Locale(identifier: "en_US")
    let timeZone = TimeZone(identifier: "America/Chicago")!
    #expect(F1Formatting.time(start, twelveHour: false, locale: locale, timeZone: timeZone) == "22:00")
    let twelveHourTime = F1Formatting.time(start, twelveHour: true, locale: locale, timeZone: timeZone)
    #expect(twelveHourTime.hasPrefix("10:00") && twelveHourTime.hasSuffix("PM"))
}

@Test @MainActor func loginItemSettingsFollowSystemState() throws {
    try LoginItemSelfTests.run()
}

@Test func liveDetailsKeepRefreshing() throws { try LiveTimingSelfTests.detailRefreshCadence() }
@Test func liveFeedDetectsEmptyAndRepeatedResponses() throws { try LiveTimingSelfTests.emptyAndRepeatedResponses() }
@Test func liveFeedHandlesTimestamps() throws { try LiveTimingSelfTests.timestampHandling() }
@Test func liveFeedStatusFreshnessTiesAndFormatting() throws { try LiveTimingSelfTests.statusFreshnessTieBreakingAndFormatting() }
@Test @MainActor func midraceTimingRecoversEveryDriver() async throws { try await LiveTimingRegressionSelfTests.joiningMidraceAndRecoveringAfterSleep() }
@Test @MainActor func partialTimingFailuresPreserveSuccessfulFeeds() async throws { try await LiveTimingRegressionSelfTests.partialFailuresPreserveTiming() }
@Test @MainActor func initialDetailFailureStillDisplaysTiming() async throws { try await LiveTimingRegressionSelfTests.initialDetailFailureStillShowsTower() }
@Test @MainActor func liveTimingRetiresCancelledAndUnauthorizedBatches() async throws { try await LiveTimingRegressionSelfTests.cancellationAndAccessRestrictionsRetireBatch() }
@Test @MainActor func trackStatusUsesRecognizedControlEvents() async throws { try await LiveTimingRegressionSelfTests.raceControlUsesRecognizedEvents() }
@Test @MainActor func delayedRaceTimingFollowsTheActualFinish() async throws { try await LiveTimingRegressionSelfTests.extendedRaceUsesCompletionSignals() }
@Test @MainActor func delayedRaceReconnectsAfterColdLaunch() async throws { try await LiveTimingRegressionSelfTests.delayedRaceReconnectsAutomatically() }
@Test @MainActor func menuBarReturnsToCountdownWhenSessionEnds() async throws { try await MenuBarSelfTests.sessionEndRestoresCountdown() }
@Test @MainActor func menuBarCountsDownToNextWeekendAfterRaceEnds() async throws { try await MenuBarSelfTests.raceEndRestoresCountdown() }
@Test @MainActor func offSeasonCountsDownToTestingAndTheOpener() async throws { try await MenuBarSelfTests.offSeasonCountsDownToTestingAndTheOpener() }
@Test func openF1AccessErrorsAndRecovery() async throws { try await F1APISelfTests.run() }
@Test @MainActor func optionalOpenF1Credentials() async throws { try await OpenF1AuthSelfTests.run() }
@Test @MainActor func notificationsRequireOptIn() async throws { try await NotificationSelfTests.firstUseAndOptIn() }
@Test @MainActor func notificationsReflectSystemPermissions() async throws { try await NotificationSelfTests.deniedAndExternalChanges() }
@Test @MainActor func notificationsPreserveExistingPreferences() async throws { try await NotificationSelfTests.existingPreferences() }
@Test @MainActor func notificationErrorsAndUnbundledExecution() async throws { try await NotificationSelfTests.errorsAndUnbundledExecution() }
@Test @MainActor func notificationCancellationAndReplacement() async throws { try await NotificationSelfTests.cancelledAndOverlappingSchedules() }
@Test @MainActor func reminderPlanAndSupportLink() throws { try NotificationSelfTests.reminderPlanAndBugReport() }
@Test @MainActor func fantasyTeamLockDeadlineAndReminders() async throws { try await NotificationSelfTests.fantasyTeamLockReminders() }
@Test @MainActor func fantasyDisplayIsIndependentOfNotifications() async throws { try await NotificationSelfTests.fantasyDisplayAndNotificationsAreIndependent() }
@Test @MainActor func multiRaceSessionRemindersStayUniqueAndIndependent() async throws { try await NotificationSelfTests.multiRaceRemindersAndIndependentDisable() }
