import AppKit
import Combine
import Foundation

@MainActor
final class SettingsStore: ObservableObject {
    private let defaults: UserDefaults

    @Published var useTwelveHourTime: Bool { didSet { defaults.set(useTwelveHourTime, forKey: "useTwelveHourTime") } }
    @Published var showFantasyLock: Bool { didSet { defaults.set(showFantasyLock, forKey: "showFantasyLock") } }
    @Published var autoLive: Bool { didSet { defaults.set(autoLive, forKey: "autoLive") } }
    @Published var liveRefreshSeconds: Int { didSet { defaults.set(liveRefreshSeconds, forKey: "liveRefreshSeconds") } }
    @Published var refreshMinutes: Int { didSet { defaults.set(refreshMinutes, forKey: "refreshMinutes") } }
    @Published var notifications: Bool { didSet { defaults.set(notifications, forKey: "notifications") } }
    @Published var fantasyTeamLockReminders: Bool { didSet { defaults.set(fantasyTeamLockReminders, forKey: "fantasyTeamLockReminders") } }
    @Published var notifyLeadMinutes: String { didSet { defaults.set(notifyLeadMinutes, forKey: "notifyLeadMinutes") } }
    @Published var notifyRace: Bool { didSet { defaults.set(notifyRace, forKey: "notifyRace") } }
    @Published var notifyQualifying: Bool { didSet { defaults.set(notifyQualifying, forKey: "notifyQualifying") } }
    @Published var notifySprint: Bool { didSet { defaults.set(notifySprint, forKey: "notifySprint") } }
    @Published var notifyPractice: Bool { didSet { defaults.set(notifyPractice, forKey: "notifyPractice") } }
    @Published private(set) var favoriteDriverIDs: Set<String> {
        didSet { defaults.set(favoriteDriverIDs.sorted(), forKey: "favoriteDriverIDs") }
    }
    private var needsFavoriteMigration: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        useTwelveHourTime = defaults.object(forKey: "useTwelveHourTime") as? Bool ?? false
        showFantasyLock = defaults.object(forKey: "showFantasyLock") as? Bool
            ?? (defaults.object(forKey: "fantasyTeamLockReminders") as? Bool ?? false)
        autoLive = defaults.object(forKey: "autoLive") as? Bool ?? true
        liveRefreshSeconds = defaults.object(forKey: "liveRefreshSeconds") as? Int ?? 12
        refreshMinutes = defaults.object(forKey: "refreshMinutes") as? Int ?? 15
        notifications = defaults.object(forKey: "notifications") as? Bool ?? false
        fantasyTeamLockReminders = defaults.object(forKey: "fantasyTeamLockReminders") as? Bool ?? false
        notifyLeadMinutes = defaults.string(forKey: "notifyLeadMinutes") ?? "30,15"
        notifyRace = defaults.object(forKey: "notifyRace") as? Bool ?? true
        notifyQualifying = defaults.object(forKey: "notifyQualifying") as? Bool ?? true
        notifySprint = defaults.object(forKey: "notifySprint") as? Bool ?? true
        notifyPractice = defaults.object(forKey: "notifyPractice") as? Bool ?? false
        if let storedFavorites = defaults.stringArray(forKey: "favoriteDriverIDs") {
            favoriteDriverIDs = Set(storedFavorites)
            needsFavoriteMigration = false
        } else {
            favoriteDriverIDs = []
            needsFavoriteMigration = true
        }
        // Preserve the previously visible Fantasy deadline once, then keep display
        // and notification preferences independent, including across launches.
        if defaults.object(forKey: "showFantasyLock") == nil {
            defaults.set(showFantasyLock, forKey: "showFantasyLock")
        }
    }

    var leadMinutes: [Int] {
        notifyLeadMinutes.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .filter { (1...1_440).contains($0) }.uniqued().sorted(by: >)
    }

    var hasReminderSelections: Bool { notifications || fantasyTeamLockReminders }

    func applyNotificationDefaultIfNeeded(authorized: Bool) {
        guard defaults.object(forKey: "notifications") == nil else { return }
        // Preserve the old default-on behavior for users who already allowed
        // notifications, without opting new or previously denied users in.
        notifications = authorized
    }

    func includes(_ session: RaceSession) -> Bool {
        switch session.group {
        case "Race": return notifyRace
        case "Qualifying": return notifyQualifying
        case "Sprint": return notifySprint
        case "Practice": return notifyPractice
        default: return false
        }
    }

    func isFavorite(_ driverID: String) -> Bool {
        favoriteDriverIDs.contains(driverID)
    }

    func setFavorite(_ driverID: String, enabled: Bool) {
        if enabled { favoriteDriverIDs.insert(driverID) }
        else { favoriteDriverIDs.remove(driverID) }
    }

    func clearFavorites() {
        favoriteDriverIDs.removeAll()
    }

    func migrateLegacyFavoriteIfNeeded(from standings: [DriverStanding]) {
        guard needsFavoriteMigration, !standings.isEmpty else { return }
        needsFavoriteMigration = false
        let query = (defaults.string(forKey: "highlightDriver") ?? "Lewis Hamilton")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let driver = standings.first(where: {
            $0.driverID.lowercased() == query || $0.code.lowercased() == query ||
                $0.familyName.lowercased() == query || $0.fullName.lowercased().contains(query)
        }) {
            favoriteDriverIDs.insert(driver.id)
        } else {
            // Persist an explicit empty selection so migration is attempted once.
            defaults.set([String](), forKey: "favoriteDriverIDs")
        }
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var data: DashboardData?
    @Published private(set) var now = Date()
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var live = LiveTimingState()
    @Published private(set) var isPollingLive = false
    @Published private(set) var liveError: String?
    @Published var liveMode = false

    let settings: SettingsStore
    let notificationController: NotificationController
    let openF1Account: OpenF1AccountController
    private let api: F1API
    private var started = false
    private var startupCompleted = false
    private var isDashboardVisible = false
    private var manualLiveChoice = false
    private var clockTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var liveTask: Task<Void, Never>?
    private var settingsSubscriptions: Set<AnyCancellable> = []
    private var lastRaceID: String?
    private var liveSessionKey: Int?
    private var completedLiveSessions: [Int: Date] = [:]
    private var refreshRequestedWhileLoading = false

    init(settings: SettingsStore, api: F1API = F1API()) {
        self.settings = settings
        self.api = api
        openF1Account = OpenF1AccountController(api: api)
        notificationController = NotificationController(settings: settings)
        bindSettings()
    }

    deinit {
        clockTask?.cancel()
        startupTask?.cancel()
        refreshTask?.cancel()
        liveTask?.cancel()
    }

    func start() {
        guard !started else { return }
        started = true
        startupTask = Task { [weak self] in
            guard let self else { return }
            await self.openF1Account.refreshStatus()
            await self.notificationController.refreshStatus()
            await self.refresh(force: false)
            guard !Task.isCancelled else { return }
            self.startupCompleted = true
            self.restartRefreshTask()
        }
        restartClockTask()
        restartLiveTask()
    }

    func setDashboardVisible(_ visible: Bool) {
        guard isDashboardVisible != visible else { return }
        isDashboardVisible = visible
        if visible { tick() }
        if started { restartClockTask() }
    }

    func refresh(force: Bool = true) async {
        guard !isLoading else {
            if force { refreshRequestedWhileLoading = true }
            return
        }
        isLoading = true
        errorMessage = nil
        defer {
            isLoading = false
            if refreshRequestedWhileLoading {
                refreshRequestedWhileLoading = false
                Task { [weak self] in
                    guard let self else { return }
                    await self.refresh(force: true)
                    await self.pollLiveIfNeeded(force: true)
                }
            }
        }
        do {
            let fresh = try await api.loadDashboard(refreshMinutes: settings.refreshMinutes, force: force, now: now)
            updateDashboard(fresh, replaceIfUnchanged: true)
            settings.migrateLegacyFavoriteIfNeeded(from: fresh.standings)
            synchronizeLiveSession()
            applyAutoLive()
            if settings.hasReminderSelections, let data { await notificationController.schedule(data: data, now: now) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleLive() {
        liveMode.toggle()
        manualLiveChoice = true
        if started { restartClockTask() }
        if liveMode {
            Task { [weak self] in await self?.pollLiveIfNeeded(force: true) }
        }
    }

    func setLiveMode(_ enabled: Bool) {
        liveMode = enabled
        manualLiveChoice = true
        if started { restartClockTask() }
        if enabled {
            Task { [weak self] in await self?.pollLiveIfNeeded(force: true) }
        }
    }

    var race: Race? { data?.race }
    var weekend: WeekendStatus {
        if let session = displayLive?.session, session.usesRaceControlEnd {
            return WeekendStatus(label: "\(session.shortName) LIVE", kind: .live, session: session)
        }
        if let session = race?.liveSession(at: now), session.usesRaceControlEnd,
           let key = session.sessionKey, completedLiveSessions[key] != nil {
            return WeekendStatus(label: "\(session.shortName) FINISHED", kind: .finished, session: session)
        }
        return race?.weekendStatus(at: now) ?? WeekendStatus(label: "FORMULA 1", kind: .idle, session: nil)
    }
    var activeFeed: (race: Race, session: RaceSession)? {
        // A delayed race can still be running after the calendar's estimated
        // recap window. Keep discovering its feed even if the overview moved on.
        for race in data?.races.reversed() ?? [] {
            if let session = race.liveFeedSession(at: now, completedSessions: completedLiveSessions) {
                return (race, session)
            }
        }
        return nil
    }
    var activeFeedSession: RaceSession? { activeFeed?.session }
    var isDisplayingLiveSession: Bool { displayLive != nil }

    private var displayLive: (race: Race, session: RaceSession)? {
        if let race, let scheduled = race.liveSession(at: now) {
            if scheduled.usesRaceControlEnd, let key = scheduled.sessionKey, completedLiveSessions[key] != nil { return nil }
            return (race, scheduled)
        }
        // Extend the live label only when the feed has actually supplied data;
        // the calendar alone cannot distinguish an overrun from a finished race.
        if let feed = activeFeed, feed.session.usesRaceControlEnd,
           let key = feed.session.sessionKey, completedLiveSessions[key] == nil,
           liveSessionKey == key, live.lastUpdateAt != nil || live.status.at != nil { return feed }
        return nil
    }
    var liveWarning: String? {
        if let liveError { return liveError }
        if let session = activeFeedSession, session.sessionKey == nil {
            return data?.liveUnavailableReason ?? "OpenF1 session details are not available yet. They will refresh automatically."
        }
        return live.freshnessWarning(at: now, refreshSeconds: settings.liveRefreshSeconds)
    }
    var nextSession: UpcomingSession? { data?.nextSession(at: now) }

    var menuBarTitle: String {
        // The post-session buffer collects late updates without extending the
        // live label once the session has actually finished.
        if isDisplayingLiveSession { return "F1 LIVE" }
        if let next = nextSession { return "F1 \(next.countdown(from: now))" }
        return isLoading ? "F1 …" : "F1"
    }

    var tooltip: String {
        if let live = displayLive { return "\(live.race.name) — \(live.session.name) live" }
        if let next = nextSession {
            let start = next.dateOnly ? "on \(F1Formatting.longDate(next.startAt, dateOnly: true))" : "in \(next.countdown(from: now))"
            return "\(next.eventName) — \(next.name) \(start)"
        }
        return race?.name ?? errorMessage ?? "F1 Live"
    }

    func standingsView(limit: Int = 5) -> (top: [DriverStanding], favorites: [FavoriteStanding]) {
        let list = data?.standings ?? []
        let top = Array(list.prefix(limit))
        let topIDs = Set(top.map(\.id))
        let leaderPoints = list.first?.points ?? 0
        let favorites = list
            .filter { settings.isFavorite($0.id) && !topIDs.contains($0.id) }
            .map { FavoriteStanding(driver: $0, gapToLeader: max(0, leaderPoints - $0.points)) }
        return (top, favorites)
    }

    func tick(at time: Date = Date()) {
        now = time
        if let data { updateDashboard(data, replaceIfUnchanged: false) }
        synchronizeLiveSession()
        applyAutoLive()
    }

    private func updateDashboard(_ snapshot: DashboardData, replaceIfUnchanged: Bool) {
        let retainedRaceIndex = snapshot.races.firstIndex { race in
            guard let session = race.raceSession, let key = session.sessionKey else { return false }
            if let finishedAt = completedLiveSessions[key] {
                return now < finishedAt.addingTimeInterval(Race.postRaceWindow)
            }
            // Evidence from a running feed takes precedence over the timetable.
            return liveSessionKey == key && (live.lastUpdateAt != nil || live.status.at != nil)
                && race.liveFeedSession(at: now)?.sessionKey == key
        }
        let index = retainedRaceIndex ?? F1API.currentRaceIndex(in: snapshot.races, at: now, completedSessions: completedLiveSessions)
        let selectedRace = snapshot.races.indices.contains(index) ? snapshot.races[index] : nil
        if index == snapshot.raceIndex {
            if replaceIfUnchanged { data = snapshot }
        } else {
            let previous = data?.race?.id == selectedRace?.id ? data : nil
            data = DashboardData(races: snapshot.races, raceIndex: index, standings: snapshot.standings,
                                 qualifying: previous?.qualifying, raceDistance: previous?.raceDistance,
                                 stale: snapshot.stale, lastUpdatedAt: snapshot.lastUpdatedAt,
                                 liveUnavailableReason: snapshot.liveUnavailableReason,
                                 supplementalSessions: snapshot.supplementalSessions)
        }
        if selectedRace?.id != lastRaceID {
            lastRaceID = selectedRace?.id
            manualLiveChoice = false
            if (selectedRace?.raceSession?.sessionKey == nil || selectedRace?.raceSession?.sessionKey != liveSessionKey), liveMode {
                liveMode = false
            }
        }
    }

    private func synchronizeLiveSession() {
        let key = activeFeedSession?.sessionKey
        guard liveSessionKey != key else { return }
        liveSessionKey = key
        live = LiveTimingState()
        liveError = nil
    }

    private func applyAutoLive() {
        guard settings.autoLive, !manualLiveChoice else { return }
        let nextLiveMode: Bool
        if let session = activeFeedSession, session.key == "race" {
            let finished = session.sessionKey.flatMap { completedLiveSessions[$0] } != nil
            nextLiveMode = openF1Account.hasCredentials
                && (!finished || session.sessionKey == race?.raceSession?.sessionKey)
        } else {
            nextLiveMode = false
        }
        if liveMode != nextLiveMode {
            liveMode = nextLiveMode
        }
    }

    private func bindSettings() {
        settings.$liveRefreshSeconds
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self, self.started else { return }
                self.restartLiveTask()
            }
            .store(in: &settingsSubscriptions)

        settings.$refreshMinutes
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                guard let self, self.started, self.startupCompleted else { return }
                self.restartRefreshTask()
            }
            .store(in: &settingsSubscriptions)

        settings.$autoLive
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.applyAutoLive()
            }
            .store(in: &settingsSubscriptions)

        let reminderChanges: [AnyPublisher<Void, Never>] = [
            settings.$notifications.dropFirst().removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$fantasyTeamLockReminders.dropFirst().removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyLeadMinutes.dropFirst().removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyRace.dropFirst().removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyQualifying.dropFirst().removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$notifySprint.dropFirst().removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$notifyPractice.dropFirst().removeDuplicates().map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(reminderChanges)
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] in self?.reminderSettingsDidChange() }
            .store(in: &settingsSubscriptions)
    }

    private func reminderSettingsDidChange() {
        if settings.hasReminderSelections, let data {
            Task { [weak self] in
                guard let self else { return }
                await self.notificationController.schedule(data: data, now: self.now)
            }
        } else {
            notificationController.clear()
        }
    }

    private func restartRefreshTask() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let minutes = max(5, self.settings.refreshMinutes)
                try? await Task.sleep(for: .seconds(minutes * 60))
                if !Task.isCancelled { await self.refresh(force: false) }
            }
        }
    }

    private func restartLiveTask() {
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollLiveIfNeeded()
                try? await Task.sleep(for: .seconds(max(5, self.settings.liveRefreshSeconds)))
            }
        }
    }

    private func restartClockTask() {
        clockTask?.cancel()
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.tick()
                let interval = self.nextClockInterval(from: self.now)
                try? await Task.sleep(for: interval)
            }
        }
    }

    private func nextClockInterval(from time: Date) -> Duration {
        if isDashboardVisible || liveMode { return .seconds(1) }
        var upcomingBoundaries: [Date] = []
        if let next = nextSession, !next.dateOnly { upcomingBoundaries.append(next.startAt) }
        if let liveEnd = displayLive?.session.endAt, liveEnd > time { upcomingBoundaries.append(liveEnd) }
        if let raceEnd = race?.raceSession?.endAt {
            let recapEnd = raceEnd.addingTimeInterval(Race.postRaceWindow)
            if recapEnd > time { upcomingBoundaries.append(recapEnd) }
        }
        guard let earliest = upcomingBoundaries.min() else { return .seconds(30) }
        let remaining = earliest.timeIntervalSince(time)
        if remaining <= 65 { return .seconds(1) }
        let untilMinuteBoundary = remaining.truncatingRemainder(dividingBy: 60)
        let waitSeconds = untilMinuteBoundary > 0 ? Int(ceil(untilMinuteBoundary)) : 60
        return .seconds(min(30, max(1, waitSeconds)))
    }

    func refreshNotificationStatus() async {
        await notificationController.refreshStatus()
        if let data { await notificationController.schedule(data: data, now: now) }
    }

    func openF1CredentialsChanged() async {
        liveError = nil
        await refresh(force: true)
        await pollLiveIfNeeded(force: true)
    }

    func pollLiveIfNeeded(force: Bool = false) async {
        guard liveMode, let session = activeFeedSession, let key = session.sessionKey, !isPollingLive else { return }
        synchronizeLiveSession()
        if !force, let last = live.lastPollAt, now.timeIntervalSince(last) < TimeInterval(max(5, settings.liveRefreshSeconds) - 1) { return }
        isPollingLive = true
        defer { isPollingLive = false }
        let details = force ? Set(LiveDetail.allCases) : live.detailsNeedingRefresh(at: now)
        do {
            let polledAt = now
            let batch = try await api.loadLive(sessionKey: key, refreshSeconds: settings.liveRefreshSeconds, currentLap: live.currentLap,
                                             details: details, positionSince: live.positions.isEmpty ? nil : live.lastPositionPollAt, now: polledAt)
            guard !Task.isCancelled, liveSessionKey == key, activeFeedSession?.sessionKey == key else { return }
            live.merge(batch, polledAt: polledAt)
            if session.usesRaceControlEnd, live.status.kind == "finished" {
                // Keep completion outside LiveTimingState so expiring the
                // post-race buffer cannot reset it and restart the same feed.
                completedLiveSessions[key] = completedLiveSessions[key] ?? (live.status.at ?? polledAt)
            }
            if let data { updateDashboard(data, replaceIfUnchanged: false) }
            liveError = batch.warning
            await openF1Account.refreshStatus()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, liveSessionKey == key, activeFeedSession?.sessionKey == key else { return }
            liveError = error.localizedDescription
            await openF1Account.refreshStatus()
        }
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
