import Foundation

enum LiveTimingSelfTests {
    static func run() throws {
        try detailRefreshCadence()
        try emptyAndRepeatedResponses()
        try timestampHandling()
        try statusFreshnessTieBreakingAndFormatting()
    }

    static func detailRefreshCadence() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = LiveTimingState()
        var detailPolls: [Int] = []
        for second in stride(from: 0, through: 144, by: 12) {
            let time = start.addingTimeInterval(TimeInterval(second))
            let includeDetails = !state.detailsNeedingRefresh(at: time).isEmpty
            if includeDetails { detailPolls.append(second) }
            state.merge(batch(at: time, details: includeDetails, lap: second / 12 + 1), polledAt: time)
        }
        try check(detailPolls == [0, 60, 120], "fast polls do not postpone detail refreshes")
        try check(state.currentLap == 11 && state.pits[44]?.count == 11, "lap counts and pits continue updating")
        try check(state.status.label == "CONTROL 11", "race-control messages continue updating")
        try check(state.lastDetailPolls.values.allSatisfy { $0 == start.addingTimeInterval(120) }, "detail timestamps are independent of last poll")
        try check(state.lastPollAt == start.addingTimeInterval(144), "fast polling keeps its own timestamp")
        try check(state.detailsNeedingRefresh(at: start.addingTimeInterval(600)) == Set(LiveDetail.allCases), "details refresh after sleep or an outage")
    }

    static func emptyAndRepeatedResponses() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = LiveTimingState()
        state.merge(batch(at: start), polledAt: start)
        let empty = LiveBatch(positions: [], intervals: [], drivers: nil, pits: nil, currentLap: nil, raceControl: nil)
        for second in [12, 24, 36] { state.merge(empty, polledAt: start.addingTimeInterval(TimeInterval(second))) }
        try check(state.rows.count == 1 && state.consecutiveEmptyPolls == 3, "empty responses are detected without discarding last-known rows")
        try check(state.lastUpdateAt == start, "empty responses do not refresh the data timestamp")
        try check(state.freshnessWarning(at: start.addingTimeInterval(36), refreshSeconds: 12) != nil, "three empty replies produce a warning")

        state.merge(batch(at: start), polledAt: start.addingTimeInterval(72))
        try check(state.freshnessWarning(at: start.addingTimeInterval(72), refreshSeconds: 12) != nil, "repeated historical rows do not hide a stale feed")
        try check(state.freshnessWarning(at: start.addingTimeInterval(72), refreshSeconds: 120) == nil, "freshness threshold accounts for slower user polling")
        let resumed = start.addingTimeInterval(84)
        state.merge(batch(at: resumed), polledAt: resumed)
        try check(state.freshnessWarning(at: resumed, refreshSeconds: 12) == nil, "fresh data clears stale warnings")
        try check(state.freshnessWarning(at: resumed.addingTimeInterval(61), refreshSeconds: 12) != nil, "clock alone detects a silent feed")
    }

    static func timestampHandling() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = LiveTimingState()
        state.merge(batch(at: start), polledAt: start)
        let newer = start.addingTimeInterval(20)
        state.merge(LiveBatch(positions: [TimedPosition(driverNumber: 44, position: 1, at: newer)], intervals: [], drivers: nil, pits: nil, currentLap: nil, raceControl: nil), polledAt: newer)
        try check(state.rows.first?.updatedAt == newer && state.lastUpdateAt == newer, "old intervals do not mask newer positions")
        state.merge(batch(at: start), polledAt: newer.addingTimeInterval(1))
        try check(state.rows.first?.position == 1 && state.lastUpdateAt == newer, "older rows cannot roll back state")
        state.merge(batch(at: nil), polledAt: newer.addingTimeInterval(2))
        try check(state.rows.first?.position == 1 && state.lastUpdateAt == newer, "undated rows do not overwrite dated state")
        var undated = LiveTimingState()
        undated.merge(batch(at: nil), polledAt: start)
        try check(undated.lastUpdateAt == nil && undated.freshnessWarning(at: start, refreshSeconds: 12) != nil, "missing timestamps do not imply fresh timing")
    }

    static func statusFreshnessTieBreakingAndFormatting() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var stopped = LiveTimingState()
        stopped.merge(batch(at: start), polledAt: start)
        stopped.merge(LiveBatch(positions: [], intervals: [], drivers: nil, pits: nil, currentLap: nil,
                                raceControl: RaceControlStatus(label: "RED FLAG", kind: "stopped", at: start.addingTimeInterval(12))),
                      polledAt: start.addingTimeInterval(12))
        let empty = LiveBatch(positions: [], intervals: [], drivers: nil, pits: nil, currentLap: nil, raceControl: nil)
        for offset in [24, 36, 48] {
            stopped.merge(empty, polledAt: start.addingTimeInterval(TimeInterval(offset)))
        }
        try check(stopped.freshnessWarning(at: start.addingTimeInterval(600), refreshSeconds: 12) == nil,
                  "red-flagged sessions do not emit false timing-delayed warnings")
        stopped.merge(LiveBatch(positions: [], intervals: [], drivers: nil, pits: nil, currentLap: nil,
                                raceControl: RaceControlStatus(label: "CHEQUERED FLAG", kind: "finished", at: start.addingTimeInterval(60))),
                      polledAt: start.addingTimeInterval(60))
        try check(stopped.freshnessWarning(at: start.addingTimeInterval(600), refreshSeconds: 12) == nil,
                  "finished sessions do not emit false timing-delayed warnings")

        var tied = LiveTimingState()
        tied.merge(LiveBatch(
            positions: [
                TimedPosition(driverNumber: 44, position: 1, at: start),
                TimedPosition(driverNumber: 1, position: 1, at: start),
                TimedPosition(driverNumber: 16, position: 1, at: start)
            ],
            intervals: [], drivers: nil, pits: nil, currentLap: nil, raceControl: nil
        ), polledAt: start)
        try check(tied.rows.map(\.number) == [1, 16, 44], "equal positions break ties deterministically by driver number")

        try check(LiveTimingState.gapText("NaN", leader: false) == "NAN", "NaN does not format as +nan")
        try check(LiveTimingState.gapText("Infinity", leader: false) == "INFINITY", "Infinity does not format as +inf")
        try check(LiveTimingState.gapText("-0.1", leader: false) == "-0.100", "negative numeric gap does not format as +-")

        try check(F1Formatting.countdown(to: start.addingTimeInterval(45), from: start) == "<1m", "sub-minute countdown shows <1m instead of 0m")
        try check(F1Formatting.countdown(to: start, from: start) == "0m", "zero remaining shows 0m")
        let utcMidnight = ISO8601DateFormatter().date(from: "2026-09-06T00:00:00Z")!
        try check(F1Formatting.shortDay(utcMidnight, dateOnly: true) == "SUN", "date-only formatting uses UTC rather than shifting backward in western timezones")
    }

    private static func batch(at time: Date?, details: Bool = false, lap: Int = 1) -> LiveBatch {
        LiveBatch(
            positions: [TimedPosition(driverNumber: 44, position: 2, at: time)],
            intervals: [TimedInterval(driverNumber: 44, interval: "1.2", gapToLeader: "1.2", at: time)],
            drivers: details ? [44: LiveDriver(number: 44, acronym: "HAM", fullName: "Lewis Hamilton", teamName: "Ferrari", teamColour: "e8002d")] : nil,
            pits: details ? [44: PitSummary(count: lap)] : nil,
            currentLap: details ? lap : nil,
            raceControl: details ? RaceControlStatus(label: "CONTROL \(lap)", kind: "caution", at: time) : nil,
            refreshedDetails: details ? Set(LiveDetail.allCases) : []
        )
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ label: String) throws {
        if !condition() { throw SelfTestError.failed(label) }
    }
}
