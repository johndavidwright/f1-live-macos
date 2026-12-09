import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum F1APIError: LocalizedError, Equatable {
    case invalidURL
    case badResponse
    case openF1AccessRestricted
    case httpStatus(service: String, code: Int)
    case oversizedResponse
    case noData(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "The F1 service URL is invalid."
        case .badResponse: return "The F1 data service returned an invalid response."
        case .openF1AccessRestricted:
            return "Live timing requires a paid OpenF1 account. Connect your own credentials in Settings; the rest of F1 Live works without an account."
        case .httpStatus(let service, let code):
            if code == 429 { return "\(service) is limiting requests. Timing will retry automatically." }
            return "\(service) is unavailable (HTTP \(code)). Please try again later."
        case .oversizedResponse: return "The F1 data response exceeded the safety limit."
        case .noData(let message): return message
        }
    }
}

struct HTTPPayload: Sendable {
    let data: Data
    let fetchedAt: Date
    let stale: Bool
}

actor CachedHTTPClient {
    let openF1Auth: OpenF1Authentication
    private let transport: F1HTTPTransport
    private let cacheDirectory: URL
    private let maximumBytes = 5 * 1_024 * 1_024
    private let clock: @Sendable () -> Date
    private var openF1AccessRetryAt: Date?
    private var accessRevision = 0

    init(
        transport: F1HTTPTransport? = nil,
        cacheDirectory: URL? = nil,
        clock: @escaping @Sendable () -> Date = { Date() },
        auth: OpenF1Authentication? = nil
    ) {
        let transport = transport ?? F1HTTP.transport()
        self.transport = transport
        self.openF1Auth = auth ?? OpenF1Authentication(transport: transport, clock: clock)
        self.clock = clock

        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheDirectory = cacheDirectory ?? base.appendingPathComponent("F1Live", isDirectory: true)
    }

    func get(_ url: URL, cacheKey: String, ttl: TimeInterval, force: Bool = false) async throws -> HTTPPayload {
        let cacheURL = cacheDirectory.appendingPathComponent(safeFilename(cacheKey)).appendingPathExtension("json")
        let cached = readCache(at: cacheURL)
        let now = clock()
        if !force, let cached, now.timeIntervalSince(cached.fetchedAt) < ttl {
            return cached
        }

        let data: Data
        do {
            guard F1HTTP.isJolpica(url) || F1HTTP.isOpenF1(url) else {
                throw F1APIError.invalidURL
            }
            let (fetchedData, response) = try await request(url)
            try validate(response, for: url)
            guard fetchedData.count <= maximumBytes else { throw F1APIError.oversizedResponse }
            data = fetchedData
        } catch {
            if error is CancellationError { throw error }
            if let cached { return HTTPPayload(data: cached.data, fetchedAt: cached.fetchedAt, stale: true) }
            throw error
        }

        // Persist cache on a best-effort basis so local disk errors never
        // discard freshly fetched API data.
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try data.write(to: cacheURL, options: .atomic)
        } catch {}
        return HTTPPayload(data: data, fetchedAt: clock(), stale: false)
    }

    func live(_ url: URL) async throws -> Data {
        guard url.scheme == "https", url.host == "api.openf1.org" else { throw F1APIError.invalidURL }
        for attempt in 0...1 {
            let (data, response) = try await request(url)
            guard let http = response as? HTTPURLResponse else { throw F1APIError.badResponse }
            if http.statusCode == 404 { return Data("[]".utf8) }
            if http.statusCode == 429, attempt == 0 {
                try await Task.sleep(for: .milliseconds(750))
                continue
            }
            try validate(http, for: url)
            guard data.count <= 2 * 1_024 * 1_024 else { throw F1APIError.oversizedResponse }
            return data
        }
        throw F1APIError.badResponse
    }

    func testOpenF1Connection() async throws {
        guard try await openF1Auth.status().clientID != nil else { throw OpenF1AuthError.missingCredentials }
        await openF1Auth.prepareConnectionTest()
        let revision = await openF1Auth.revision
        let url = URL(string: "https://api.openf1.org/v1/sessions?session_key=latest")!
        let (data, response) = try await request(url)
        try validate(response, for: url)
        guard data.count <= maximumBytes, (try? JSONSerialization.jsonObject(with: data)) is [Any] else {
            throw F1APIError.badResponse
        }
        try await openF1Auth.markVerified(revision: revision)
    }

    private func request(_ url: URL) async throws -> (Data, URLResponse) {
        let isOpenF1 = F1HTTP.isOpenF1(url)
        if url.host == "api.openf1.org", !isOpenF1 { throw F1APIError.invalidURL }
        if !isOpenF1 { return try await transport(URLRequest(url: url)) }
        let revision = await openF1Auth.revision
        if accessRevision != revision {
            openF1AccessRetryAt = nil
            accessRevision = revision
        }
        if let retryAt = openF1AccessRetryAt, clock() < retryAt { throw F1APIError.openF1AccessRestricted }

        for attempt in 0...1 {
            let authorization = try await openF1Auth.authorization(for: url)
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            if let token = authorization.token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let (data, response) = try await transport(request)
            // Removing or replacing credentials must also retire work already
            // in flight, so it cannot restore an old connection or cache entry.
            guard authorization.revision == (await openF1Auth.revision) else { throw CancellationError() }
            guard let http = response as? HTTPURLResponse else { throw F1APIError.badResponse }
            if http.statusCode == 401, let token = authorization.token, attempt == 0 {
                await openF1Auth.invalidateToken(token, revision: authorization.revision)
                continue
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                if authorization.token != nil {
                    await openF1Auth.markAccessDenied(revision: authorization.revision)
                    throw OpenF1AuthError.accessDenied
                }
                openF1AccessRetryAt = clock().addingTimeInterval(5 * .minute)
                accessRevision = authorization.revision
                throw F1APIError.openF1AccessRestricted
            }
            if (200..<300).contains(http.statusCode) {
                openF1AccessRetryAt = nil
                if authorization.token != nil {
                    try? await openF1Auth.markVerified(revision: authorization.revision)
                }
            }
            return (data, response)
        }
        throw OpenF1AuthError.accessDenied
    }

    private func validate(_ response: URLResponse, for url: URL) throws {
        guard let http = response as? HTTPURLResponse else { throw F1APIError.badResponse }
        let isOpenF1 = url.host == "api.openf1.org"
        guard (200..<300).contains(http.statusCode) else {
            throw F1APIError.httpStatus(service: isOpenF1 ? "OpenF1" : "Jolpica", code: http.statusCode)
        }
        if isOpenF1 { openF1AccessRetryAt = nil }
    }

    private func readCache(at url: URL) -> HTTPPayload? {
        guard let data = try? Data(contentsOf: url), data.count <= maximumBytes else { return nil }
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        return HTTPPayload(data: data, fetchedAt: values?.contentModificationDate ?? .distantPast, stale: false)
    }

    private func safeFilename(_ value: String) -> String {
        value.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "-", options: .regularExpression)
    }
}

final class F1API: Sendable {
    private static let isoWithFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoStandard = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    private let client: CachedHTTPClient
    let openF1Auth: OpenF1Authentication

    init(client: CachedHTTPClient = CachedHTTPClient()) {
        self.client = client
        self.openF1Auth = client.openF1Auth
    }

    func testOpenF1Connection() async throws { try await client.testOpenF1Connection() }

    func loadDashboard(refreshMinutes: Int, force: Bool = false, now: Date = Date()) async throws -> DashboardData {
        var calendarPayload = try await fetch(
            try makeJolpicaURL(["current", "races"], query: ["format": "json", "limit": "100"]),
            key: "calendar-current",
            ttl: 12 * .hour,
            force: force
        )
        var races = try parseRaces(calendarPayload.data)

        var raceIndex = Self.currentRaceIndex(in: races, at: now)
        if raceIndex < 0, let year = Int(races.last?.season ?? "") {
            if let nextURL = try? makeJolpicaURL(["\(year + 1)", "races"], query: ["format": "json", "limit": "100"]),
               let next = try? await fetch(nextURL, key: "calendar-\(year + 1)", ttl: 12 * .hour, force: force),
               let parsed = try? parseRaces(next.data), !parsed.isEmpty {
                calendarPayload = next
                races = parsed
                raceIndex = Self.currentRaceIndex(in: races, at: now)
            }
        }

        let season = Self.validatedSeason(races.first?.season) ?? String(Calendar(identifier: .gregorian).component(.year, from: now))
        async let sessionsPayload: Result<HTTPPayload, Error> = {
            do {
                return .success(try await self.fetchOpenF1Sessions(for: season, force: force))
            } catch { return .failure(error) }
        }()
        async let standingsPayload: HTTPPayload? = {
            guard let url = try? self.makeJolpicaURL([season, "driverstandings"], query: ["format": "json", "limit": "100"]) else { return nil }
            return try? await self.fetch(url, key: "driver-standings-\(season)", ttl: TimeInterval(max(5, refreshMinutes)) * .minute, force: force)
        }()
        let (sessionOutcome, standingsResult) = await (sessionsPayload, standingsPayload)
        let sessionResult = try? sessionOutcome.get()
        let liveUnavailableReason: String?
        if case .failure(let error) = sessionOutcome { liveUnavailableReason = error.localizedDescription }
        else { liveUnavailableReason = nil }

        if let sessionResult, let openSessions = try? parseOpenF1Sessions(sessionResult.data) {
            races = races.map { Self.refine($0, with: openSessions) }
            raceIndex = Self.currentRaceIndex(in: races, at: now)
        }
        let standings = (try? standingsResult.map { try parseStandings($0.data) }) ?? []

        // Jolpica doesn't include testing and can lag the next season's schedule.
        let supplementalSeason: String?
        if races.isEmpty || (raceIndex == 0 && now < races[0].weekendStartAt) {
            supplementalSeason = season
        } else if raceIndex < 0 {
            supplementalSeason = Int(season).map { String($0 + 1) }
        } else {
            supplementalSeason = nil
        }
        var supplementalSessions: [UpcomingSession] = []
        var supplementalPayloads: [HTTPPayload] = []
        if let supplementalSeason {
            let schedule: HTTPPayload?
            if supplementalSeason == season {
                schedule = sessionResult
            } else {
                schedule = try? await fetchOpenF1Sessions(for: supplementalSeason, force: force)
            }
            if let schedule,
               let sessions = try? parseOpenF1Sessions(schedule.data), sessions.contains(where: { $0.startAt > now }),
               let meetingsURL = try? makeOpenF1URL("meetings", ["year": supplementalSeason]),
               let meetings = try? await fetch(meetingsURL, key: "openf1-meetings-\(supplementalSeason)", ttl: 12 * .hour, force: force),
               let names = try? parseOpenF1MeetingNames(meetings.data, testingOnly: raceIndex >= 0) {
                supplementalSessions = sessions.compactMap { session in
                    guard session.startAt > now, let key = session.meetingKey, let name = names[key] else { return nil }
                    return UpcomingSession(eventName: name, name: session.name, startAt: session.startAt)
                }
                if !supplementalSessions.isEmpty { supplementalPayloads = [schedule, meetings] }
            }
        }
        guard !races.isEmpty || !supplementalSessions.isEmpty else {
            throw F1APIError.noData("The season calendar is empty.")
        }

        var qualifying: QualifyingResult?
        var distance: Int?
        var detailPayloads: [HTTPPayload] = []
        if races.indices.contains(raceIndex) {
            let race = races[raceIndex]
            async let qualifyingPayload: HTTPPayload? = {
                guard let session = race.qualifyingSession, session.state(at: now) == .done else { return nil }
                guard let url = try? self.makeJolpicaURL([season, "\(race.round)", "qualifying"], query: ["format": "json"]) else { return nil }
                return try? await self.fetch(url, key: "qualifying-\(season)-\(race.round)", ttl: 15 * .minute, force: force)
            }()
            async let distancePayload: HTTPPayload? = {
                guard let circuitID = Self.validatedCircuitID(race.circuitID),
                      let url = try? self.makeJolpicaURL(["circuits", circuitID, "results", "1"], query: ["format": "json", "limit": "100"]) else { return nil }
                return try? await self.fetch(url, key: "distance-\(circuitID)", ttl: 30 * .day, force: force)
            }()
            let (qPayload, dPayload) = await (qualifyingPayload, distancePayload)
            if let qPayload {
                qualifying = try? parseQualifying(qPayload.data)
                detailPayloads.append(qPayload)
            }
            if let dPayload {
                distance = try? parseRaceDistance(dPayload.data)
                detailPayloads.append(dPayload)
            }
        }

        // Only treat primary Jolpica data (or supplemental OpenF1 data when the
        // calendar itself is empty) as offline/stale; an unauthenticated OpenF1
        // session-metadata fallback should not mark an online race dashboard offline.
        let primaryPayloads = [calendarPayload, standingsResult].compactMap { $0 } + detailPayloads
            + (races.isEmpty ? supplementalPayloads : [])
        let allPayloads = primaryPayloads + [sessionResult].compactMap { $0 } + supplementalPayloads
        return DashboardData(
            races: races,
            raceIndex: raceIndex,
            standings: standings,
            qualifying: qualifying,
            raceDistance: distance,
            stale: primaryPayloads.contains(where: \.stale),
            lastUpdatedAt: allPayloads.map(\.fetchedAt).max() ?? now,
            liveUnavailableReason: liveUnavailableReason,
            supplementalSessions: supplementalSessions
        )
    }

    func loadLive(sessionKey: Int, refreshSeconds: Int, currentLap: Int,
                  details: Set<LiveDetail> = Set(LiveDetail.allCases), positionSince: Date? = nil,
                  now: Date = Date()) async throws -> LiveBatch {
        let upper = Self.isoStandard.format(now.addingTimeInterval(1))
        let intervalWindow = TimeInterval(max(20, refreshSeconds * 2 + 5))
        let intervalLower = Self.isoStandard.format(now.addingTimeInterval(-intervalWindow))
        let session = ["session_key": "\(sessionKey)"]
        var unavailable: [String] = []

        // Fetch sequentially within OpenF1's request budget, but retain each
        // successful endpoint when another endpoint fails or cannot be decoded.
        func load<Value>(_ path: String, label: String, items: [String: String],
                         decode: (Data) throws -> Value) async throws -> Value? {
            do {
                let data = try await client.live(try makeOpenF1URL(path, items))
                try Task.checkCancellation()
                return try decode(data)
            } catch {
                try Task.checkCancellation()
                // Auth changes retire the entire in-flight connection. Never
                // merge responses from credentials that have been removed.
                if error is CancellationError || error is OpenF1AuthError ||
                    (error as? F1APIError) == .openF1AccessRestricted { throw error }
                unavailable.append(label)
                return nil
            }
        }

        var positionItems = session.merging(["date<": upper]) { _, new in new }
        // A cold connection needs every driver's last position, even if it
        // has not changed recently. Subsequent polls overlap the last successful
        // query, covering sleep/outages without downloading the whole session.
        if let positionSince {
            positionItems["date>"] = Self.isoStandard.format(positionSince.addingTimeInterval(-intervalWindow))
        }
        let positions = try await load("position", label: "positions", items: positionItems, decode: parsePositions)
        let intervals = try await load("intervals", label: "intervals",
                                       items: session.merging(["date>": intervalLower, "date<": upper]) { _, new in new },
                                       decode: parseIntervals)
        // Control messages are sparse, so read the session history on each
        // fast poll. A long red flag or a late join must not lose track status.
        let control = try await load("race_control", label: "race control",
                                     items: session.merging(["date<": upper]) { _, new in new }, decode: parseRaceControl)
        var drivers: [Int: LiveDriver]?
        var pits: [Int: PitSummary]?
        var lap: Int?
        var refreshed: Set<LiveDetail> = []
        if details.contains(.drivers) {
            drivers = try await load("drivers", label: "driver details", items: session, decode: parseDrivers)
            if drivers != nil { refreshed.insert(.drivers) }
        }
        if details.contains(.pits) {
            pits = try await load("pit", label: "pit stops", items: session, decode: parsePits)
            if pits != nil { refreshed.insert(.pits) }
        }
        if details.contains(.laps) {
            let result: Int?? = try await load("laps", label: "laps",
                                               items: session.merging(["lap_number>": "\(max(0, currentLap))"]) { _, new in new },
                                               decode: parseCurrentLap)
            lap = result ?? nil
            if result != nil { refreshed.insert(.laps) }
        }
        return LiveBatch(
            positions: positions ?? [], intervals: intervals ?? [], drivers: drivers, pits: pits,
            currentLap: lap, raceControl: control ?? nil, positionPolledAt: positions == nil ? nil : now,
            refreshedDetails: refreshed,
            warning: unavailable.isEmpty ? nil : "Timing partially unavailable · \(unavailable.joined(separator: ", ")). Retrying automatically."
        )
    }

    private func fetch(_ url: URL, key: String, ttl: TimeInterval, force: Bool) async throws -> HTTPPayload {
        try await client.get(url, cacheKey: key, ttl: ttl, force: force)
    }

    private func makeJolpicaURL(_ segments: [String], query: [String: String]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.jolpi.ca"
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != "..",
                  !segment.contains("/"), !segment.contains("?"), !segment.contains("#") else {
                throw F1APIError.invalidURL
            }
        }
        components.path = "/ergast/f1/" + segments.joined(separator: "/") + "/"
        components.queryItems = query.sorted { $0.key < $1.key }.map(URLQueryItem.init)
        guard let url = components.url, F1HTTP.isJolpica(url) else { throw F1APIError.invalidURL }
        return url
    }

    private func fetchOpenF1Sessions(for season: String, force: Bool) async throws -> HTTPPayload {
        let url = try makeOpenF1URL("sessions", ["year": season])
        return try await fetch(url, key: "openf1-sessions-\(season)", ttl: 6 * .hour, force: force)
    }

    private func makeOpenF1URL(_ path: String, _ items: [String: String]) throws -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "api.openf1.org"
        parts.path = "/v1/\(path)"
        parts.queryItems = items.sorted { $0.key < $1.key }.map(URLQueryItem.init)
        guard let url = parts.url, F1HTTP.isOpenF1(url) else { throw F1APIError.invalidURL }
        return url
    }

    static func validatedSeason(_ raw: String?) -> String? {
        guard let raw, raw.count == 4, raw.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return raw
    }

    static func validatedCircuitID(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.count <= 64,
              raw.unicodeScalars.allSatisfy({
                  ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-"
              }) else { return nil }
        return raw
    }

    static func currentRaceIndex(in races: [Race], at now: Date, completedSessions: [Int: Date] = [:]) -> Int {
        races.firstIndex {
            let actualEnd = $0.raceSession?.sessionKey.flatMap { completedSessions[$0] }
            let end = actualEnd ?? $0.raceSession?.endAt ?? $0.raceStartAt
            return now < end.addingTimeInterval(Race.postRaceWindow)
        } ?? -1
    }

    static func refine(_ race: Race, with openSessions: [OpenF1Session]) -> Race {
        var result = race
        var meetingKey: Int?
        result.sessions = race.sessions.map { scheduled in
            let candidates = openSessions.filter { sessionTypesMatch(scheduled, $0) }
            guard let best = candidates.min(by: {
                abs($0.startAt.timeIntervalSince(scheduled.startAt)) < abs($1.startAt.timeIntervalSince(scheduled.startAt))
            }), abs(best.startAt.timeIntervalSince(scheduled.startAt)) < 6 * .hour else { return scheduled }
            meetingKey = meetingKey ?? best.meetingKey
            var updated = scheduled
            updated.startAt = best.startAt
            updated.endAt = best.endAt ?? scheduled.endAt
            updated.dateOnly = false
            updated.exactEnd = best.endAt != nil
            updated.sessionKey = best.sessionKey
            return updated
        }.sorted { $0.startAt < $1.startAt }
        result.meetingKey = meetingKey
        return result
    }

    private static func sessionTypesMatch(_ scheduled: RaceSession, _ live: OpenF1Session) -> Bool {
        let name = live.name.lowercased()
        let type = live.type.lowercased()
        switch scheduled.key {
        case "fp1": return name == "practice 1"
        case "fp2": return name == "practice 2"
        case "fp3": return name == "practice 3"
        case "quali": return type == "qualifying" && !name.contains("sprint")
        case "sq": return name.contains("sprint") && (name.contains("qualif") || name.contains("shootout"))
        case "sprint": return name == "sprint" || (type == "race" && name.contains("sprint"))
        case "race": return type == "race" && !name.contains("sprint")
        default: return false
        }
    }
}

// MARK: - API decoding

private extension F1API {
    struct RacesEnvelope: Decodable { let MRData: RaceMRData }
    struct RaceMRData: Decodable { let RaceTable: RaceTable }
    struct RaceTable: Decodable { let Races: [RaceDTO] }
    struct RaceDTO: Decodable {
        let season: String
        let round: String
        let raceName: String
        let url: String?
        let Circuit: CircuitDTO
        let date: String
        let time: String?
        let FirstPractice: StampDTO?
        let SecondPractice: StampDTO?
        let ThirdPractice: StampDTO?
        let SprintQualifying: StampDTO?
        let SprintShootout: StampDTO?
        let Sprint: StampDTO?
        let Qualifying: StampDTO?
        let Results: [RaceResultDTO]?
    }
    struct CircuitDTO: Decodable {
        let circuitId: String
        let circuitName: String
        let url: String?
        let Location: LocationDTO
    }
    struct LocationDTO: Decodable { let lat: String?; let long: String?; let locality: String; let country: String }
    struct StampDTO: Decodable { let date: String; let time: String? }

    struct OpenSessionDTO: Decodable {
        let sessionKey: Int
        let meetingKey: Int?
        let sessionType: String
        let sessionName: String
        let dateStart: String
        let dateEnd: String?
        let isCancelled: Bool?
        enum CodingKeys: String, CodingKey {
            case sessionKey = "session_key", meetingKey = "meeting_key", sessionType = "session_type"
            case sessionName = "session_name", dateStart = "date_start", dateEnd = "date_end", isCancelled = "is_cancelled"
        }
    }

    struct OpenMeetingDTO: Decodable {
        let meetingKey: Int
        let name: String
        let country: String?
        let isCancelled: Bool?

        enum CodingKeys: String, CodingKey {
            case meetingKey = "meeting_key", name = "meeting_name", country = "country_name", isCancelled = "is_cancelled"
        }
    }

    struct StandingsEnvelope: Decodable { let MRData: StandingsMRData }
    struct StandingsMRData: Decodable { let StandingsTable: StandingsTable }
    struct StandingsTable: Decodable { let StandingsLists: [StandingsList] }
    struct StandingsList: Decodable { let DriverStandings: [StandingDTO]? }
    struct StandingDTO: Decodable {
        let position: String
        let points: String
        let wins: String
        let Driver: DriverDTO
        let Constructors: [ConstructorDTO]
    }
    struct DriverDTO: Decodable {
        let driverId: String
        let code: String?
        let givenName: String
        let familyName: String
    }
    struct ConstructorDTO: Decodable { let constructorId: String; let name: String }

    struct QualifyingEnvelope: Decodable { let MRData: QualifyingMRData }
    struct QualifyingMRData: Decodable { let RaceTable: QualifyingRaceTable }
    struct QualifyingRaceTable: Decodable { let Races: [QualifyingRaceDTO] }
    struct QualifyingRaceDTO: Decodable {
        let season: String
        let round: String
        let QualifyingResults: [QualifyingDTO]
    }
    struct QualifyingDTO: Decodable {
        let position: String
        let Driver: DriverDTO
        let Constructor: ConstructorDTO
        let Q1: String?
        let Q2: String?
        let Q3: String?
    }
    struct RaceResultDTO: Decodable { let laps: String }

    struct PositionDTO: Decodable {
        let driverNumber: Int
        let position: Int
        let date: String?
        enum CodingKeys: String, CodingKey { case driverNumber = "driver_number", position, date }
    }
    struct IntervalDTO: Decodable {
        let driverNumber: Int
        let interval: FlexibleValue?
        let gapToLeader: FlexibleValue?
        let date: String?
        enum CodingKeys: String, CodingKey { case driverNumber = "driver_number", interval, gapToLeader = "gap_to_leader", date }
    }
    struct LiveDriverDTO: Decodable {
        let driverNumber: Int
        let nameAcronym: String?
        let fullName: String?
        let teamName: String?
        let teamColour: String?
        enum CodingKeys: String, CodingKey {
            case driverNumber = "driver_number", nameAcronym = "name_acronym", fullName = "full_name"
            case teamName = "team_name", teamColour = "team_colour"
        }
    }
    struct PitDTO: Decodable {
        let driverNumber: Int
        let lapNumber: Int?
        let pitDuration: Double?
        enum CodingKeys: String, CodingKey { case driverNumber = "driver_number", lapNumber = "lap_number", pitDuration = "pit_duration" }
    }
    struct LapDTO: Decodable { let lapNumber: Int; enum CodingKeys: String, CodingKey { case lapNumber = "lap_number" } }
    struct ControlDTO: Decodable {
        let category: String?
        let flag: String?
        let scope: String?
        let message: String?
        let date: String?
    }

    enum FlexibleValue: Decodable {
        case string(String)
        case number(Double)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Double.self) { self = .number(number); return }
            self = .string((try? container.decode(String.self)) ?? "")
        }

        var text: String {
            switch self {
            case .string(let value): return value
            case .number(let value): return String(value)
            }
        }
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }

    func parseRaces(_ data: Data) throws -> [Race] {
        let rows = try decode(RacesEnvelope.self, from: data).MRData.RaceTable.Races
        let specs: [(String, String, String, String, KeyPath<RaceDTO, StampDTO?>)] = [
            ("fp1", "FP1", "Practice 1", "Practice", \.FirstPractice),
            ("fp2", "FP2", "Practice 2", "Practice", \.SecondPractice),
            ("sq", "SQ", "Sprint Qualifying", "Sprint", \.SprintQualifying),
            ("sq", "SQ", "Sprint Qualifying", "Sprint", \.SprintShootout),
            ("fp3", "FP3", "Practice 3", "Practice", \.ThirdPractice),
            ("sprint", "SPR", "Sprint", "Sprint", \.Sprint),
            ("quali", "QUAL", "Qualifying", "Qualifying", \.Qualifying)
        ]
        let durations = ["fp1": 65, "fp2": 65, "fp3": 65, "sq": 50, "sprint": 65, "quali": 70, "race": 140]

        return rows.compactMap { row in
            guard let raceStamp = parseErgast(date: row.date, time: row.time) else { return nil }
            var sessions: [RaceSession] = []
            var keys = Set<String>()
            for spec in specs {
                guard !keys.contains(spec.0), let stamp = row[keyPath: spec.4], let parsed = parseErgast(date: stamp.date, time: stamp.time) else { continue }
                keys.insert(spec.0)
                sessions.append(RaceSession(
                    key: spec.0, shortName: spec.1, name: spec.2, group: spec.3,
                    startAt: parsed.date, endAt: parsed.date.addingTimeInterval(TimeInterval(durations[spec.0] ?? 60) * .minute),
                    dateOnly: parsed.dateOnly, exactEnd: false, sessionKey: nil
                ))
            }
            sessions.append(RaceSession(
                key: "race", shortName: "RACE", name: "Race", group: "Race", startAt: raceStamp.date,
                endAt: raceStamp.date.addingTimeInterval(TimeInterval(durations["race"]!) * .minute),
                dateOnly: raceStamp.dateOnly, exactEnd: false, sessionKey: nil
            ))
            sessions.sort { $0.startAt < $1.startAt }
            return Race(
                season: row.season, round: Int(row.round) ?? 0, name: row.raceName, wikiURL: row.url.flatMap(URL.init),
                circuitID: row.Circuit.circuitId, circuitName: row.Circuit.circuitName,
                circuitURL: row.Circuit.url.flatMap(URL.init), locality: row.Circuit.Location.locality,
                country: row.Circuit.Location.country, latitude: row.Circuit.Location.lat.flatMap(Double.init),
                longitude: row.Circuit.Location.long.flatMap(Double.init), sessions: sessions, meetingKey: nil
            )
        }.sorted { $0.raceStartAt < $1.raceStartAt }
    }

    func parseOpenF1Sessions(_ data: Data) throws -> [OpenF1Session] {
        try decode([OpenSessionDTO].self, from: data).compactMap { row in
            guard row.isCancelled != true, let start = parseISO(row.dateStart) else { return nil }
            return OpenF1Session(sessionKey: row.sessionKey, meetingKey: row.meetingKey, type: row.sessionType, name: row.sessionName, startAt: start, endAt: row.dateEnd.flatMap(parseISO))
        }.sorted { $0.startAt < $1.startAt }
    }

    func parseOpenF1MeetingNames(_ data: Data, testingOnly: Bool) throws -> [Int: String] {
        let meetings = try decode([OpenMeetingDTO].self, from: data)
        return meetings.reduce(into: [:]) { names, meeting in
            let isTesting = meeting.name.localizedCaseInsensitiveContains("test")
            guard meeting.isCancelled != true, !testingOnly || isTesting else { return }
            let location = isTesting ? meeting.country.map { " · \($0)" } ?? "" : ""
            names[meeting.meetingKey] = meeting.name + location
        }
    }

    func parseStandings(_ data: Data) throws -> [DriverStanding] {
        let rows = try decode(StandingsEnvelope.self, from: data).MRData.StandingsTable.StandingsLists.first?.DriverStandings ?? []
        return rows.enumerated().map { index, row in
            let team = row.Constructors.last
            return DriverStanding(
                position: Int(row.position) ?? index + 1, points: Double(row.points) ?? 0, wins: Int(row.wins) ?? 0,
                driverID: row.Driver.driverId, code: row.Driver.code ?? String(row.Driver.familyName.prefix(3)).uppercased(),
                givenName: row.Driver.givenName, familyName: row.Driver.familyName,
                constructorID: team?.constructorId ?? "", constructorName: team?.name ?? ""
            )
        }.sorted { $0.position < $1.position }
    }

    func parseQualifying(_ data: Data) throws -> QualifyingResult? {
        guard let race = try decode(QualifyingEnvelope.self, from: data).MRData.RaceTable.Races.first else { return nil }
        let rows = race.QualifyingResults.enumerated().map { index, row in
            QualifyingPosition(
                position: Int(row.position) ?? index + 1, driverID: row.Driver.driverId,
                code: row.Driver.code ?? String(row.Driver.familyName.prefix(3)).uppercased(),
                fullName: "\(row.Driver.givenName) \(row.Driver.familyName)", familyName: row.Driver.familyName,
                constructorID: row.Constructor.constructorId, constructorName: row.Constructor.name,
                bestTime: row.Q3 ?? row.Q2 ?? row.Q1 ?? "—"
            )
        }.sorted { $0.position < $1.position }
        return QualifyingResult(season: race.season, round: Int(race.round) ?? 0, positions: rows)
    }

    func parseRaceDistance(_ data: Data) throws -> Int? {
        let rows = try decode(RacesEnvelope.self, from: data).MRData.RaceTable.Races
        return rows.last?.Results?.first.flatMap { Int($0.laps) }
    }

    func parsePositions(_ data: Data) throws -> [TimedPosition] {
        try decode([PositionDTO].self, from: data).map { TimedPosition(driverNumber: $0.driverNumber, position: $0.position, at: $0.date.flatMap(parseISO)) }
    }

    func parseIntervals(_ data: Data) throws -> [TimedInterval] {
        try decode([IntervalDTO].self, from: data).map {
            TimedInterval(driverNumber: $0.driverNumber, interval: $0.interval?.text, gapToLeader: $0.gapToLeader?.text, at: $0.date.flatMap(parseISO))
        }
    }

    func parseDrivers(_ data: Data) throws -> [Int: LiveDriver] {
        var result: [Int: LiveDriver] = [:]
        for row in try decode([LiveDriverDTO].self, from: data) {
            result[row.driverNumber] = LiveDriver(
                number: row.driverNumber, acronym: row.nameAcronym ?? "", fullName: row.fullName ?? "",
                teamName: row.teamName ?? "", teamColour: row.teamColour ?? ""
            )
        }
        return result
    }

    func parsePits(_ data: Data) throws -> [Int: PitSummary] {
        var result: [Int: PitSummary] = [:]
        for row in try decode([PitDTO].self, from: data) {
            var item = result[row.driverNumber] ?? PitSummary()
            item.count += 1
            if let lap = row.lapNumber, lap >= (item.lastLap ?? 0) { item.lastLap = lap; item.lastDuration = row.pitDuration }
            result[row.driverNumber] = item
        }
        return result
    }

    func parseCurrentLap(_ data: Data) throws -> Int? {
        try decode([LapDTO].self, from: data).map(\.lapNumber).max()
    }

    func parseRaceControl(_ data: Data) throws -> RaceControlStatus? {
        let rows = try decode([ControlDTO].self, from: data)
        let ordered = rows.enumerated().map { (row: $0.element, at: $0.element.date.flatMap(parseISO), order: $0.offset) }
            .sorted {
                if $0.at == $1.at { return $0.order > $1.order }
                return ($0.at ?? .distantPast) > ($1.at ?? .distantPast)
            }
        for item in ordered {
            let row = item.row
            let category = row.category?.uppercased() ?? ""
            let flag = row.flag?.uppercased() ?? ""
            let scope = row.scope?.uppercased() ?? ""
            let message = row.message?.uppercased() ?? ""
            let at = item.at
            func status(_ label: String, _ kind: String) -> RaceControlStatus {
                RaceControlStatus(label: label, kind: kind, at: at)
            }
            if category == "SAFETYCAR" {
                if message == "SAFETY CAR IN PIT LANE" || message == "SAFETY CAR WITHDRAWN" || message == "VIRTUAL SAFETY CAR ENDED" {
                    return status("RUNNING", "green")
                }
                if message.hasPrefix("VIRTUAL SAFETY CAR ENDING") { return status("VSC ENDING", "caution") }
                if message.hasPrefix("VIRTUAL SAFETY CAR DEPLOYED") { return status("VIRTUAL SAFETY CAR", "caution") }
                if message.hasPrefix("SAFETY CAR IN THIS LAP") { return status("SC ENDING", "caution") }
                if message.hasPrefix("SAFETY CAR DEPLOYED") { return status("SAFETY CAR", "caution") }
            }
            if category == "SESSIONSTATUS" {
                switch message {
                case "SESSION FINISHED", "SESSION ENDED", "SESSION CANCELLED": return status("SESSION FINISHED", "finished")
                case "SESSION ABORTED", "SESSION STOPPED", "SESSION SUSPENDED": return status("SESSION STOPPED", "stopped")
                case "SESSION STARTED", "SESSION RESUMED": return status("RUNNING", "green")
                default: break
                }
            }
            if category == "FLAG", scope == "TRACK" {
                if flag == "RED" { return status("RED FLAG", "stopped") }
                if flag == "CHEQUERED" { return status("CHEQUERED FLAG", "finished") }
                if flag.contains("YELLOW") { return status("YELLOW FLAG", "caution") }
                if flag == "GREEN" || flag == "CLEAR" { return status("RUNNING", "green") }
            }
        }
        return nil
    }

    func parseErgast(date: String, time: String?) -> (date: Date, dateOnly: Bool)? {
        if let time, let parsed = parseISO("\(date)T\(time)") { return (parsed, false) }
        guard date.count == 10, let parsed = try? Self.isoStandard.parse("\(date)T00:00:00Z") else { return nil }
        return (parsed, true)
    }

    func parseISO(_ value: String) -> Date? {
        if let parsed = try? Self.isoWithFractional.parse(value) { return parsed }
        return try? Self.isoStandard.parse(value)
    }
}
