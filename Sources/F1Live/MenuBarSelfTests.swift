import Foundation

enum MenuBarSelfTests {
    @MainActor
    static func offSeasonCountsDownToTestingAndTheOpener() async throws {
        for hasJolpicaOpener in [false, true] {
            let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let suiteName = "F1LiveOffSeasonTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: cache)
            }
            let client = CachedHTTPClient(transport: { request in
                let url = request.url!
                let body: String
                switch url.path {
                case "/ergast/f1/current/races": body = raceEndCalendar(hasNextRace: false)
                case "/ergast/f1/2027/races":
                    body = hasJolpicaOpener ? seasonOpener : "{\"MRData\":{\"RaceTable\":{\"Races\":[]}}}"
                case "/v1/sessions" where url.query == "year=2027": body = offSeasonSessions
                case "/v1/meetings" where url.query == "year=2027": body = offSeasonMeetings
                default: body = "[]"
                }
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, cacheDirectory: cache, auth: OpenF1Authentication(storage: MemoryOpenF1Credentials()))
            let store = AppStore(settings: SettingsStore(defaults: defaults), api: F1API(client: client))
            store.tick(at: date("2026-12-08T12:00:00Z"))
            await store.refresh()
            try check(store.errorMessage == nil, "the dashboard loads between seasons")
            try check(store.nextSession?.eventName == "Pre-Season Testing · Bahrain" && store.nextSession?.name == "Day 1",
                      "the countdown includes pre-season testing before the first race weekend")
            try check(store.menuBarTitle == "F1 77d 16h", "the menu bar counts down to testing across the year boundary")

            store.tick(at: date("2027-02-24T04:00:00Z"))
            try check(store.nextSession?.eventName == "Bahrain Grand Prix" && store.nextSession?.name == "Practice 1",
                      "the countdown skips cancelled sessions and advances to the opener without refreshing")
            try check((store.race != nil) == hasJolpicaOpener, "the fallback doesn't replace the race dashboard")
        }
    }

    @MainActor
    static func raceEndRestoresCountdown() async throws {
        for exactEnd in [true, false] {
            for hasNextRace in [true, false] {
                let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let suiteName = "F1LiveRaceEndTests.\(UUID().uuidString)"
                let defaults = UserDefaults(suiteName: suiteName)!
                defer {
                    defaults.removePersistentDomain(forName: suiteName)
                    try? FileManager.default.removeItem(at: cache)
                }
                let client = CachedHTTPClient(transport: { request in
                    let url = request.url!
                    let body: String
                    if url.host == "api.jolpi.ca", url.path.contains("/current/races") {
                        body = raceEndCalendar(hasNextRace: hasNextRace)
                    } else if url.host == "api.jolpi.ca", url.path.contains("/2027/races") {
                        body = "{\"MRData\":{\"RaceTable\":{\"Races\":[]}}}"
                    } else if url.host == "api.openf1.org" {
                        body = exactEnd ? raceEndSessions : "[]"
                    } else {
                        body = "[]"
                    }
                    return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }, cacheDirectory: cache, auth: OpenF1Authentication(storage: MemoryOpenF1Credentials()))
                let store = AppStore(settings: SettingsStore(defaults: defaults), api: F1API(client: client))
                store.tick(at: date("2026-10-25T19:59:59Z"))
                await store.refresh()
                try check(store.race?.raceSession?.exactEnd == exactEnd, "race fixture uses the expected end source")
                let finish = store.race!.raceSession!.endAt
                store.tick(at: finish.addingTimeInterval(-1))
                try check(store.menuBarTitle == "F1 LIVE" && store.isDisplayingLiveSession, "the race stays live until its end")

                // No refresh is needed to leave the finished race behind in
                // the menu bar, even while its dashboard recap remains visible.
                for (time, countdown) in [
                    (finish, "F1 4d 20h"),
                    (finish.addingTimeInterval(30 * .minute - 1), exactEnd ? "F1 4d 20h" : "F1 4d 19h"),
                    (finish.addingTimeInterval(30 * .minute), exactEnd ? "F1 4d 20h" : "F1 4d 19h"),
                    (date("2026-10-26T12:00:00Z"), "F1 4d 6h"),
                    (date("2026-10-26T22:30:00Z"), "F1 3d 20h")
                ] {
                    store.tick(at: time)
                    let inRecapWindow = time < finish.addingTimeInterval(30 * .minute)
                    let expectedRace = inRecapWindow ? "United States Grand Prix" : (hasNextRace ? "Mexico City Grand Prix" : nil)
                    try check(store.race?.name == expectedRace, "the dashboard advances after thirty minutes without a refresh")
                    if inRecapWindow {
                        try check(store.weekend.kind == .finished, "the completed race stays visible throughout its recap window")
                    }
                    try check(store.menuBarTitle == (hasNextRace ? countdown : "F1"), "a finished race never supplies a past countdown")
                    try check(!store.isDisplayingLiveSession, "menu bar live icon turns off once the race ends")
                    if hasNextRace {
                        try check(store.tooltip.hasPrefix("Mexico City Grand Prix — Practice 1 in "), "the tooltip names the next weekend and session")
                    }
                }
                // A cold launch the following day must make the same selection.
                let cold = AppStore(settings: SettingsStore(defaults: defaults), api: F1API(client: client))
                cold.tick(at: date("2026-10-26T12:00:00Z"))
                await cold.refresh()
                try check(cold.race?.name == (hasNextRace ? "Mexico City Grand Prix" : nil), "a fresh launch skips yesterday's race")
                try check(cold.menuBarTitle == (hasNextRace ? "F1 4d 6h" : "F1"), "a fresh launch counts down to the next weekend")
                await store.refresh()
                try check(store.menuBarTitle == (hasNextRace ? "F1 3d 20h" : "F1"), "refreshing after the recap window preserves the menu bar state")
                try check(store.race?.name == (hasNextRace ? "Mexico City Grand Prix" : nil), "the dashboard advances after the recap window")
            }
        }
    }

    @MainActor
    static func sessionEndRestoresCountdown() async throws {
        // Exercise the menu bar through a clock tick, without a network refresh
        // or credentials. OpenF1 supplies an exact end; Jolpica alone estimates it.
        for exactEnd in [true, false] {
            let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let suiteName = "F1LiveMenuBarTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer {
                defaults.removePersistentDomain(forName: suiteName)
                try? FileManager.default.removeItem(at: cache)
            }
            let client = CachedHTTPClient(transport: { request in
                let url = request.url!
                let body: String
                if url.host == "api.jolpi.ca", url.path.contains("/races") { body = calendar }
                else if url.host == "api.openf1.org" { body = exactEnd ? sessions : "[]" }
                else { body = "[]" }
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, cacheDirectory: cache, auth: OpenF1Authentication(storage: MemoryOpenF1Credentials()))
            let store = AppStore(settings: SettingsStore(defaults: defaults), api: F1API(client: client))
            let start = date("2026-09-04T14:00:00Z")
            let finish = start.addingTimeInterval((exactEnd ? 60 : 65) * .minute)
            store.tick(at: start.addingTimeInterval(-1))
            await store.refresh()
            try check(store.race?.sessions.first?.exactEnd == exactEnd, "fixture uses the expected session end source")
            try check(store.menuBarTitle != "F1 LIVE", "menu bar does not label a future session live")

            for time in [start, finish.addingTimeInterval(-1)] {
                store.tick(at: time)
                try check(store.menuBarTitle == "F1 LIVE", "menu bar stays live through the final second of FP2")
                try check(store.tooltip == "Italian Grand Prix — Practice 2 live", "tooltip identifies the active session")
            }
            store.tick(at: finish)
            let countdown = exactEnd ? "F1 19h 30m" : "F1 19h 25m"
            try check(store.menuBarTitle == countdown, "menu bar returns to the FP3 countdown exactly when FP2 ends")
            try check(store.tooltip.hasPrefix("Italian Grand Prix — Practice 3 in "), "tooltip also moves to the next session")
            if exactEnd {
                try check(store.activeFeedSession?.key == "fp2", "late timing data can still arrive after the menu bar stops saying live")
                try check(!store.isDisplayingLiveSession, "menu bar live icon does not stay active during the post-session buffer")
            }
            store.tick(at: finish.addingTimeInterval(20 * .minute))
            try check(store.menuBarTitle != "F1 LIVE", "the timing-feed buffer never reactivates the live label")
            store.tick(at: date("2026-09-05T10:30:00Z"))
            try check(store.menuBarTitle == "F1 LIVE" && store.tooltip == "Italian Grand Prix — Practice 3 live",
                      "the next session becomes live when it starts")
        }
    }

    private static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    private static func check(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw SelfTestError.failed(message) }
    }

    private static func raceEndCalendar(hasNextRace: Bool) -> String {
        let next = hasNextRace ? """
        ,{"season":"2026","round":"19","raceName":"Mexico City Grand Prix",
          "Circuit":{"circuitId":"rodriguez","circuitName":"Hermanos Rodriguez","Location":{"locality":"Mexico City","country":"Mexico"}},
          "date":"2026-11-01","time":"20:00:00Z",
          "FirstPractice":{"date":"2026-10-30","time":"18:30:00Z"}}
        """ : ""
        return """
        {"MRData":{"RaceTable":{"Races":[{
          "season":"2026","round":"18","raceName":"United States Grand Prix",
          "Circuit":{"circuitId":"americas","circuitName":"Circuit of the Americas","Location":{"locality":"Austin","country":"USA"}},
          "date":"2026-10-25","time":"20:00:00Z"
        }\(next)]}}}
        """
    }

    private static let raceEndSessions = """
    [{"session_key":42,"meeting_key":10,"session_type":"Race","session_name":"Race",
      "date_start":"2026-10-25T20:00:00Z","date_end":"2026-10-25T22:00:00Z"}]
    """

    private static let seasonOpener = """
    {"MRData":{"RaceTable":{"Races":[{
      "season":"2027","round":"1","raceName":"Bahrain Grand Prix",
      "Circuit":{"circuitId":"bahrain","circuitName":"Bahrain International Circuit","Location":{"locality":"Sakhir","country":"Bahrain"}},
      "date":"2027-03-14","time":"15:00:00Z","FirstPractice":{"date":"2027-03-12","time":"11:30:00Z"}
    }]}}}
    """

    private static let offSeasonMeetings = """
    [{"meeting_key":1,"meeting_name":"Pre-Season Testing","country_name":"Bahrain"},
     {"meeting_key":2,"meeting_name":"Bahrain Grand Prix"},
     {"meeting_key":3,"meeting_name":"Cancelled Test","is_cancelled":true}]
    """

    private static let offSeasonSessions = """
    [{"session_key":10,"meeting_key":1,"session_type":"Practice","session_name":"Day 1","date_start":"2027-02-24T04:00:00Z"},
     {"session_key":11,"meeting_key":1,"session_type":"Practice","session_name":"Day 2","date_start":"2027-02-25T04:00:00Z","is_cancelled":true},
     {"session_key":12,"meeting_key":3,"session_type":"Practice","session_name":"Day 1","date_start":"2027-02-28T04:00:00Z"},
     {"session_key":13,"meeting_key":2,"session_type":"Practice","session_name":"Practice 1","date_start":"2027-03-12T11:30:00Z"}]
    """

    private static let calendar = """
    {"MRData":{"RaceTable":{"Races":[{
      "season":"2026","round":"14","raceName":"Italian Grand Prix",
      "Circuit":{"circuitId":"monza","circuitName":"Monza","Location":{"locality":"Monza","country":"Italy"}},
      "date":"2026-09-06","time":"13:00:00Z",
      "SecondPractice":{"date":"2026-09-04","time":"14:00:00Z"},
      "ThirdPractice":{"date":"2026-09-05","time":"10:30:00Z"}
    }]}}}
    """
    private static let sessions = """
    [{"session_key":11355,"meeting_key":1293,"session_type":"Practice","session_name":"Practice 2",
      "date_start":"2026-09-04T14:00:00Z","date_end":"2026-09-04T15:00:00Z"},
     {"session_key":11356,"meeting_key":1293,"session_type":"Practice","session_name":"Practice 3",
      "date_start":"2026-09-05T10:30:00Z","date_end":"2026-09-05T11:30:00Z"}]
    """
}
