// PingBar — a native macOS menu bar multi-host ping monitor.
// One status item per host: signal-strength bars colored green→red + avg latency.
// Click opens a settings panel (Vorssaint-style popover). No runtime dependencies.
// Build: ./build.sh — SPDX-License-Identifier: MIT

import AppKit
import Combine
import SwiftUI

// MARK: - Model

struct Probe: Equatable {
    enum Outcome: Equatable {
        case ok(milliseconds: Double)
        case timeout
        case error
    }
    let date: Date
    let outcome: Outcome

    var latency: Double? {
        if case .ok(let ms) = outcome { return ms }
        return nil
    }
}

struct HostConfig: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var host: String
    var label: String
    /// Probe method: HTTPS HEAD request instead of ICMP ping.
    var useHTTPS: Bool = false

    init(host: String, label: String? = nil, useHTTPS: Bool = false) {
        self.host = host
        self.label = (label?.isEmpty == false) ? label! : host
        self.useHTTPS = useHTTPS
    }

    private enum CodingKeys: String, CodingKey {
        case id, host, label, useHTTPS
    }

    /// Tolerant decoding: hosts saved before `useHTTPS` existed decode as ICMP.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        host = try container.decode(String.self, forKey: .host)
        let decodedLabel = try container.decodeIfPresent(String.self, forKey: .label)
        label = (decodedLabel?.isEmpty == false) ? decodedLabel! : host
        useHTTPS = try container.decodeIfPresent(Bool.self, forKey: .useHTTPS) ?? false
    }
}

/// Signal quality against the session's own baseline, not absolute numbers.
/// green — latency near the session average; orange — a strong latency rise;
/// red — packet loss. Bars: 4 = at baseline, 2/1 = strongly up, 0 = loss.
enum Quality: Int, CaseIterable {
    case dead = 0, poor = 1, elevated = 2, normal = 4

    var color: NSColor {
        switch self {
        case .normal: return NSColor.systemGreen
        case .elevated: return NSColor.systemYellow
        case .poor: return NSColor.systemOrange
        case .dead: return NSColor.systemRed
        }
    }

    var swatch: Color {
        switch self {
        case .normal: return .green
        case .elevated: return .yellow
        case .poor: return .orange
        case .dead: return .red
        }
    }

    var summary: String {
        switch self {
        case .normal: return "норма"
        case .elevated: return "задержка выросла"
        case .poor: return "задержка сильно выросла"
        case .dead: return "потери пакетов"
        }
    }

    static func from(avgMs: Double?, baselineMs: Double?, lossFraction: Double) -> Quality {
        // Packet loss always wins — red.
        if lossFraction >= 0.05 { return .dead }
        guard let avg = avgMs, let baseline = baselineMs, baseline > 0 else { return .normal }
        let rise = avg / baseline
        switch rise {
        case ..<2.0: return .normal
        case ..<3.0: return .elevated
        default: return .poor
        }
    }
}

final class HostStats: ObservableObject, Identifiable {
    private(set) var config: HostConfig
    private(set) var probes: [Probe] = []
    let windowSize = 20

    /// Slow exponential average of successful latencies over the whole session.
    /// The quality colors compare the recent window average against this
    /// baseline, so the icon is green when latency is normal *for this
    /// connection* (a 120 ms Wi‑Fi link can still be green).
    private(set) var baselineMs: Double?
    private let baselineAlpha = 0.08
    private var warmedUp = false

    init(config: HostConfig) { self.config = config }
    var id: UUID { config.id }

    var avgMs: Double? {
        let l = probes.compactMap(\.latency)
        guard !l.isEmpty else { return nil }
        return l.reduce(0, +) / Double(l.count)
    }

    var jitterMs: Double? {
        let l = probes.compactMap(\.latency)
        guard l.count > 1 else { return nil }
        let avg = l.reduce(0, +) / Double(l.count)
        let variance = l.reduce(0) { $0 + ($1 - avg) * ($1 - avg) } / Double(l.count)
        return variance.squareRoot()
    }

    var lossFraction: Double {
        guard !probes.isEmpty else { return 0 }
        let bad = probes.filter { $0.latency == nil }.count
        return Double(bad) / Double(probes.count)
    }

    var quality: Quality {
        Quality.from(avgMs: avgMs, baselineMs: baselineMs, lossFraction: lossFraction)
    }
    var last: Probe? { probes.last }

    func record(_ probe: Probe) {
        // Warm-up: the first probe after start/reset pays a one-off DNS
        // resolve (HTTPS adds TCP+TLS too) — that noise must not pollute the
        // window average or seed the baseline, so the probe is discarded.
        if !warmedUp {
            warmedUp = true
            return
        }
        probes.append(probe)
        if probes.count > windowSize { probes.removeFirst(probes.count - windowSize) }
        if let ms = probe.latency {
            if let base = baselineMs {
                baselineMs = base + baselineAlpha * (ms - base)
            } else {
                baselineMs = ms
            }
        }
    }

    /// Drop the probe window and the session baseline (address change, wake).
    /// The next probe is a warm-up again — the route/DNS may have changed.
    func reset() {
        probes = []
        baselineMs = nil
        warmedUp = false
    }

    /// Statistics make no sense for a different address — drop them when the
    /// host changes; a label-only edit keeps them.
    func apply(_ newConfig: HostConfig) {
        if config.host != newConfig.host { reset() }
        config = newConfig
    }
}

final class PingModel: ObservableObject {
    static let shared = PingModel()

    @Published private(set) var hosts: [HostStats] = []

    var interval: TimeInterval {
        get {
            let v = UserDefaults.standard.double(forKey: "interval")
            return v == 0 ? 5 : v
        }
        set { UserDefaults.standard.set(newValue, forKey: "interval") }
    }

    private static let hostsKey = "hosts"

    func loadHosts() {
        if let data = UserDefaults.standard.data(forKey: Self.hostsKey),
           let decoded = try? JSONDecoder().decode([HostConfig].self, from: data), !decoded.isEmpty {
            hosts = decoded.map(HostStats.init)
            return
        }
        hosts = [HostConfig(host: "1.1.1.1", label: "Cloudflare"),
                 HostConfig(host: "8.8.8.8", label: "Google")].map(HostStats.init)
        saveHosts()
    }

    func saveHosts() {
        if let data = try? JSONEncoder().encode(hosts.map(\.config)) {
            UserDefaults.standard.set(data, forKey: Self.hostsKey)
        }
    }

    func remove(_ config: HostConfig) {
        hosts.removeAll { $0.config.id == config.id }
        saveHosts()
    }

    func add(_ config: HostConfig) {
        hosts.append(HostStats(config: config))
        saveHosts()
    }

    func update(_ config: HostConfig) {
        guard let stats = hosts.first(where: { $0.config.id == config.id }) else { return }
        stats.apply(config)
        saveHosts()
    }
}

// MARK: - Ping worker

final class PingWorker {
    var onProbe: ((HostStats) -> Void)?

    private var timer: Timer?
    private var inFlight = Set<UUID>()

    private lazy var httpsSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        return URLSession(configuration: config, delegate: ProbeTrustDelegate(), delegateQueue: nil)
    }()

    func start() {
        stop()
        let t = Timer(timeInterval: PingModel.shared.interval, repeats: true) { [weak self] _ in
            self?.probeAll()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        probeAll()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func probeAll() {
        for stats in PingModel.shared.hosts { probe(stats) }
    }

    func probe(_ stats: HostStats) {
        if stats.config.useHTTPS {
            probeHTTPS(stats)
        } else {
            probeICMP(stats)
        }
    }

    private func probeICMP(_ stats: HostStats) {
        guard !inFlight.contains(stats.config.id) else { return }
        inFlight.insert(stats.config.id)
        let started = Date()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/ping")
        process.arguments = ["-c", "1", "-W", "3000", "-t", "4", stats.config.host]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try process.run()
        } catch {
            inFlight.remove(stats.config.id)
            finish(stats, Probe(date: started, outcome: .error))
            return
        }

        DispatchQueue.global(qos: .utility).async { [weak self, id = stats.config.id] in
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(data: data, encoding: .utf8) ?? ""
            let outcome: Probe.Outcome
            if let range = text.range(of: "time=[0-9.]+ ms", options: .regularExpression),
               let ms = Double(text[range].dropFirst(5).dropLast(3)) {
                outcome = .ok(milliseconds: ms)
            } else {
                outcome = .timeout
            }
            DispatchQueue.main.async {
                self?.inFlight.remove(id)
                self?.finish(stats, Probe(date: started, outcome: outcome))
            }
        }
    }

    /// HTTPS probe: measure the full HTTP round trip (TCP + TLS + request).
    /// Any HTTP response — success included 405/501 for HEAD; only network
    /// errors and timeouts count as loss. Server certificates are not validated
    /// (ProbeTrustDelegate + ATS off in Info.plist), and any TLS-level failure
    /// still counts as "server answered" (isTLSLevelError).
    private func probeHTTPS(_ stats: HostStats) {
        guard !inFlight.contains(stats.config.id) else { return }
        inFlight.insert(stats.config.id)
        let started = Date()
        let host = stats.config.host
        let urlString = host.contains("://") ? host : "https://" + host
        guard let url = URL(string: urlString) else {
            inFlight.remove(stats.config.id)
            finish(stats, Probe(date: started, outcome: .error))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        httpsSession.dataTask(with: request) { [weak self, id = stats.config.id] _, response, error in
            let outcome: Probe.Outcome
            if (error == nil && response != nil) || Self.isTLSLevelError(error) {
                let ms = Date().timeIntervalSince(started) * 1000
                outcome = .ok(milliseconds: ms)
            } else {
                outcome = .timeout
            }
            DispatchQueue.main.async {
                self?.inFlight.remove(id)
                self?.finish(stats, Probe(date: started, outcome: outcome))
            }
        }.resume()
    }

    /// TLS-layer failures (certificate or handshake) mean the server did answer
    /// on that port — the probe only asks "is it up?", so they count as success.
    private static func isTLSLevelError(_ error: Error?) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid,
             .clientCertificateRejected,
             .clientCertificateRequired:
            return true
        default:
            return false
        }
    }

    private func finish(_ stats: HostStats, _ probe: Probe) {
        stats.record(probe)
        onProbe?(stats)
    }
}

/// Accepts any server certificate (self-signed, IP-only CN, expired) for the
/// HTTPS probe session. The probe measures reachability/latency only: it sends a
/// bare HEAD with no credentials and discards the response, so trusting an
/// unverified peer leaks nothing. Never reuse this delegate for real requests.
final class ProbeTrustDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// Shared per-day ipinfo request budget (region + hop lookups): 150/day,
/// persisted under "geoRequests.<yyyy-MM-dd>" — yesterday's spend ages out.
enum IpinfoBudget {
    static let dailyLimit = 150

    private static var dayKey: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return "geoRequests." + formatter.string(from: Date())
    }

    static var count: Int {
        UserDefaults.standard.integer(forKey: dayKey)
    }

    static var isExhausted: Bool { count >= dailyLimit }

    static func spend() {
        UserDefaults.standard.set(count + 1, forKey: dayKey)
    }
}

// MARK: - Geo watcher (exit location)

/// Tracks the internet exit location via https://ipinfo.io/json and republishes
/// it to the UI. The API is rate-limited, so requests are guarded by a 60 s
/// cooldown and a 150/day budget (persisted per-day in UserDefaults).
final class GeoWatcher: ObservableObject {
    struct RegionInfo: Equatable {
        let countryCode: String
        let city: String
        let region: String
        let ip: String
    }

    /// Why a region refresh is requested — decides whether it survives the
    /// cooldown / daily-budget gates.
    enum Reason {
        case startup       // app launch (the very first request bypasses the cooldown)
        case wake          // Mac woke from sleep
        case becameDead    // a host went red
        case recovered     // a host recovered from red
        case becamePoor    // a host degraded normal → poor
        case heartbeat     // 30-minute timer
    }

    static let shared = GeoWatcher()

    @Published private(set) var region: RegionInfo?
    @Published private(set) var hasRequested = false

    private let session: URLSession
    private var lastRequestAt: Date?
    private var retryPending = false
    private var wakeObserver: NSObjectProtocol?
    private var heartbeatTimer: Timer?
    private let cooldown: TimeInterval = 60
    private let retryDelay: TimeInterval = 30

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        session = URLSession(configuration: config)
    }

    deinit {
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        heartbeatTimer?.invalidate()
    }

    func start() {
        requestRegion(reason: .startup)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.requestRegion(reason: .wake)
        }
        let timer = Timer(timeInterval: 30 * 60, repeats: true) { [weak self] _ in
            self?.requestRegion(reason: .heartbeat)
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    // MARK: request

    func requestRegion(reason: Reason) {
        if IpinfoBudget.isExhausted {
            switch reason {
            case .startup, .wake, .becameDead:
                break // high-priority triggers stay allowed past the budget
            case .recovered, .becamePoor, .heartbeat:
                return
            }
        }
        // Cooldown; the first startup request is exempt.
        if reason != .startup, let lastRequestAt,
           Date().timeIntervalSince(lastRequestAt) < cooldown { return }
        performRequest(isRetry: false)
    }

    private func performRequest(isRetry: Bool) {
        lastRequestAt = Date()
        IpinfoBudget.spend()
        hasRequested = true
        var request = URLRequest(url: URL(string: "https://ipinfo.io/json")!)
        request.timeoutInterval = 8
        session.dataTask(with: request) { [weak self] data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok = error == nil && (200..<300).contains(statusCode) && data != nil
            DispatchQueue.main.async {
                guard let self else { return }
                if ok, let data,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let country = json["country"] as? String {
                    self.region = RegionInfo(
                        countryCode: country,
                        city: json["city"] as? String ?? "",
                        region: json["region"] as? String ?? "",
                        ip: json["ip"] as? String ?? ""
                    )
                    self.retryPending = false
                } else if !isRetry && !self.retryPending {
                    // One retry after 30 s — not a new trigger; each actual
                    // request still counts toward the daily budget.
                    self.retryPending = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + self.retryDelay) { [weak self] in
                        guard let self, self.retryPending else { return }
                        self.retryPending = false
                        self.performRequest(isRetry: true)
                    }
                } else {
                    self.retryPending = false
                }
            }
        }.resume()
    }

    /// "DE" → 🇩🇪 via regional indicator symbols; nil for unknown codes.
    static func flagEmoji(forCountryCode code: String) -> String? {
        let upper = code.uppercased()
        guard upper.count == 2, upper.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        let base: UInt32 = 0x1F1E6 - 65 // 65 = "A"
        var scalars = String.UnicodeScalarView()
        for scalar in upper.unicodeScalars {
            guard let flag = UnicodeScalar(base + scalar.value) else { return nil }
            scalars.insert(flag, at: scalars.endIndex)
        }
        return String(scalars)
    }

    /// "Регион: 🇩🇪 Berlin, Germany (1.2.3.4)" / "Регион: неизвестен".
    var displayText: String {
        guard let region else { return "Регион: неизвестен" }
        let flag = Self.flagEmoji(forCountryCode: region.countryCode) ?? "🌐"
        return "Регион: \(flag) \(region.city), \(region.region) (\(region.ip))"
    }
}

// MARK: - Menu bar controller

final class StatusItemController: NSObject, NSWindowDelegate {
    private var statusItem: NSStatusItem?
    private let worker = PingWorker()
    private let popover = NSPopover()
    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?
    private let geo = GeoWatcher.shared
    private var regionCancellable: AnyCancellable?
    private var wakeObserver: NSObjectProtocol?
    /// Previous quality per host — drives the geo re-request triggers.
    private var lastQuality: [UUID: Quality] = [:]
    /// One traceroute window per host; a repeat click restarts the run.
    private var tracerouteWindows: [UUID: NSWindow] = [:]
    private var tracerouteRunners: [UUID: TracerouteRunner] = [:]
    private var tracerouteLookups: [UUID: HopLookupService] = [:]

    override init() {
        super.init()
        PingModel.shared.loadHosts()

        popover.behavior = .transient
        popover.contentSize = NSSize(width: 360, height: 420)
        popover.contentViewController = NSHostingController(rootView: PanelView(
            onSettingsChanged: { [weak self] in self?.applySettingsChange() },
            onTraceroute: { [weak self] stats in self?.showTraceroute(for: stats) }
        ))

        installOutsideClickMonitors()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.action = #selector(togglePanel(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item

        worker.onProbe = { [weak self] stats in self?.handleProbe(stats) }
        refreshAll()
        worker.start()

        regionCancellable = geo.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshAll() } }
        geo.start()

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.handleWake()
        }
    }

    deinit {
        if let globalEventMonitor { NSEvent.removeMonitor(globalEventMonitor) }
        if let localEventMonitor { NSEvent.removeMonitor(localEventMonitor) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    }

    /// After sleep the route/VPN may have changed: drop every host's window
    /// and baseline, probe immediately and restart the timer for reliability.
    /// (The geo re-request on wake is handled inside GeoWatcher.)
    private func handleWake() {
        for stats in PingModel.shared.hosts { stats.reset() }
        lastQuality = [:]
        worker.start() // stop + fresh timer + immediate probeAll
        refreshAll()
    }

    /// `.transient` alone relies on app deactivation, but we keep the app
    /// active (NSApp.activate in togglePanel) so keyboard focus works — so
    /// outside clicks are handled manually:
    /// - global monitor: clicks/scrolls in OTHER apps → close;
    /// - local monitor: clicks in OUR app, outside the popover window → close,
    ///   except clicks in a status-bar window (status item buttons) — those
    ///   are left for togglePanel, so the same icon toggles the popover and
    ///   another icon switches to it.
    private func installOutsideClickMonitors() {
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            self.popover.performClose(nil)
        }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            guard let eventWindow = event.window else { return event }
            let popoverWindow = self.popover.contentViewController?.view.window
            if eventWindow === popoverWindow { return event }
            if Self.isStatusBarWindow(eventWindow) { return event }
            self.popover.performClose(nil)
            return event
        }
    }

    /// NSStatusBarWindow is not exposed to Swift — match by class name.
    private static func isStatusBarWindow(_ window: NSWindow) -> Bool {
        String(describing: type(of: window)) == "NSStatusBarWindow"
    }

    private func applySettingsChange() {
        let currentIds = Set(PingModel.shared.hosts.map(\.config.id))
        lastQuality = lastQuality.filter { currentIds.contains($0.key) }
        worker.start()
        refreshAll()
    }

    // MARK: quality transitions → geo triggers

    private func handleProbe(_ stats: HostStats) {
        let newQuality = stats.quality
        let id = stats.config.id
        if let old = lastQuality[id] {
            if old != .dead && newQuality == .dead {
                geo.requestRegion(reason: .becameDead)
            } else if old == .dead && newQuality != .dead {
                geo.requestRegion(reason: .recovered)
            } else if old == .normal && newQuality == .poor {
                geo.requestRegion(reason: .becamePoor)
            }
        }
        lastQuality[id] = newQuality
        refreshAll()
    }

    // MARK: status item title

    /// One status item for the whole app: the exit-country flag followed by a
    /// compact row of colored numbers, one per host — avg latency colored by
    /// that host's quality, hosts separated by a thin "·".
    private func refreshAll() {
        guard let button = statusItem?.button else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)

        let text = NSMutableAttributedString()
        // Flag prefix: country flag when known, else 🌐 (dim until a request
        // has actually been made).
        if let region = geo.region, let flag = GeoWatcher.flagEmoji(forCountryCode: region.countryCode) {
            text.append(NSAttributedString(string: flag + " ", attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.labelColor,
            ]))
        } else {
            text.append(NSAttributedString(string: "🌐 ", attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: geo.hasRequested ? NSColor.labelColor : NSColor.tertiaryLabelColor,
            ]))
        }
        for (index, stats) in PingModel.shared.hosts.enumerated() {
            if index > 0 {
                text.append(NSAttributedString(string: "·", attributes: [
                    .font: font,
                    .foregroundColor: NSColor.tertiaryLabelColor,
                ]))
            }
            let quality = stats.quality
            // Same rule for every quality: avg if we have one, ∅ if probes
            // exist but none succeeded, … when there is nothing yet.
            // «…» means "no data yet", not "all good" — dim it to gray.
            let noData = stats.avgMs == nil && stats.probes.isEmpty
            let title = stats.avgMs.map { String(format: "%.0f", $0.rounded()) }
                ?? (stats.probes.isEmpty ? "…" : "∅")
            text.append(NSAttributedString(string: title, attributes: [
                .font: font,
                .foregroundColor: noData ? NSColor.tertiaryLabelColor : quality.color,
            ]))
        }

        button.image = nil
        button.attributedTitle = text
        let hostLines = PingModel.shared.hosts
            .map { "\($0.config.label): \(Self.tooltip($0))" }
        button.toolTip = ([geo.displayText] + hostLines).joined(separator: "\n")
    }

    static func tooltip(_ stats: HostStats) -> String {
        let avg = stats.avgMs.map { String(format: "среднее %.0f мс", $0) } ?? "нет данных"
        let jitter = stats.jitterMs.map { String(format: ", джиттер %.0f мс", $0) } ?? ""
        let loss = Int((stats.lossFraction * 100).rounded())
        let base = stats.baselineMs.map { String(format: ", база сессии %.0f мс", $0) } ?? ""
        let proto = stats.config.useHTTPS ? "HTTPS" : "ICMP"
        return "\(avg)\(base)\(jitter), потери \(loss)% · \(proto)"
    }

    // MARK: traceroute windows

    /// Show (or reuse) the traceroute window for a host and start a fresh run.
    private func showTraceroute(for stats: HostStats) {
        let id = stats.config.id
        let runner: TracerouteRunner
        if let existing = tracerouteRunners[id] {
            runner = existing
        } else {
            runner = TracerouteRunner()
            tracerouteRunners[id] = runner
        }
        let lookup: HopLookupService
        if let existing = tracerouteLookups[id] {
            lookup = existing
        } else {
            lookup = HopLookupService()
            tracerouteLookups[id] = lookup
        }

        if let window = tracerouteWindows[id] {
            // Guard against a collapsed frame (e.g. after odd state restores).
            if window.frame.width < 560 || window.frame.height < 420 {
                window.setFrame(
                    NSRect(x: window.frame.midX - 280, y: window.frame.midY - 210,
                           width: 560, height: 420),
                    display: true
                )
            }
            window.makeKeyAndOrderFront(nil)
        } else {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Трассировка до \(stats.config.label) (\(stats.config.host))"
            window.contentMinSize = NSSize(width: 480, height: 320)
            window.contentViewController = NSHostingController(
                rootView: TracerouteView(runner: runner, lookup: lookup)
            )
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            tracerouteWindows[id] = window
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        runner.start(host: stats.config.host)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        guard let id = tracerouteWindows.first(where: { $0.value === window })?.key else { return }
        tracerouteRunners[id]?.terminate()
        tracerouteLookups[id]?.cancelAll()
        tracerouteWindows[id] = nil
        tracerouteRunners[id] = nil
        tracerouteLookups[id] = nil
    }

    // MARK: panel

    @objc private func togglePanel(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// MARK: - Panel UI (SwiftUI) — opens on click, Vorssaint-style

struct PanelView: View {
    var onSettingsChanged: () -> Void
    var onTraceroute: (HostStats) -> Void

    @ObservedObject private var model = PingModel.shared
    @ObservedObject private var geo = GeoWatcher.shared
    @AppStorage("interval") private var interval = 5.0
    @State private var newHost = ""
    @State private var tick = Date()
    @State private var editingHostID: UUID?
    @State private var editLabel = ""
    @State private var editHost = ""
    @State private var editUseHTTPS = false

    private let tickTimer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ping")
                .font(.system(size: 13, weight: .semibold))

            Text(geo.displayText)
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(model.hosts) { stats in
                hostRow(stats)
            }

            HStack(spacing: 6) {
                TextField("8.8.8.8 или ya.ru", text: $newHost)
                    .textFieldStyle(.roundedBorder)
                Button("Добавить") {
                    let trimmed = newHost.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else { return }
                    model.add(HostConfig(host: trimmed))
                    newHost = ""
                    onSettingsChanged()
                }
                .disabled(newHost.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            Divider()

            Picker("Интервал", selection: $interval) {
                Text("2 с").tag(2.0)
                Text("5 с").tag(5.0)
                Text("10 с").tag(10.0)
                Text("30 с").tag(30.0)
            }
            .controlSize(.small)
            .onChange(of: interval) { _, _ in onSettingsChanged() }

            Text("🟢 задержка около среднего по сессии · 🟡 задержка выросла (2–3×) · 🟠 сильно выросла (>3×) · 🔴 потери пакетов. Число — средняя задержка за 20 проверок; среднее сессии — в подписи.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(width: 360, height: 420)
        .onReceive(tickTimer) { _ in tick = Date() }
    }

    @ViewBuilder
    private func hostRow(_ stats: HostStats) -> some View {
        if editingHostID == stats.config.id {
            editRow(stats)
        } else {
            let quality = stats.quality
            HStack(spacing: 10) {
                BarsView(quality: quality)
                    .frame(width: 18, height: 13)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(stats.config.label).font(.system(size: 12, weight: .medium))
                        Text(stats.config.useHTTPS ? "HTTPS" : "ICMP")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(StatusItemController.tooltip(stats))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .id(tick)
                }
                Spacer()
                Text(stats.avgMs.map { String(format: "%.0f мс", $0) } ?? "∅")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(quality.swatch)
                Button {
                    onTraceroute(stats)
                } label: {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Трассировка")
                Button {
                    editLabel = stats.config.label
                    editHost = stats.config.host
                    editUseHTTPS = stats.config.useHTTPS
                    editingHostID = stats.config.id
                } label: {
                    Image(systemName: "pencil")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Редактировать")
                Button {
                    model.remove(stats.config)
                    onSettingsChanged()
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Убрать хост")
            }
            .padding(.vertical, 2)
        }
    }

    private func editRow(_ stats: HostStats) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Название", text: $editLabel)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            HStack(spacing: 6) {
                TextField("Адрес", text: $editHost)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit { commitEdit(stats) }
                Button("Сохранить") {
                    commitEdit(stats)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(editHost.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Отмена") {
                    editingHostID = nil
                }
                .keyboardShortcut(.cancelAction)
            }
            Toggle("Проверять по HTTPS (вместо ICMP)", isOn: $editUseHTTPS)
                .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    /// Enter or «Сохранить»: trim the address, fall back to host for an empty
    /// label (HostConfig.init), keep the id so the status item survives.
    private func commitEdit(_ stats: HostStats) {
        let trimmedHost = editHost.trimmingCharacters(in: .whitespaces)
        guard editingHostID == stats.config.id, !trimmedHost.isEmpty else { return }
        var updated = HostConfig(host: trimmedHost, label: editLabel, useHTTPS: editUseHTTPS)
        updated.id = stats.config.id
        model.update(updated)
        editingHostID = nil
        onSettingsChanged()
    }
}

/// The same signal bars the menu bar shows, in SwiftUI for the panel.
struct BarsView: View {
    let quality: Quality

    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(0..<4, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1)
                    .fill(index < quality.rawValue ? quality.swatch : Color.primary.opacity(0.12))
                    .frame(width: 2.5, height: 3 + CGFloat(index) * 2.4)
            }
        }
        .frame(maxHeight: 13, alignment: .bottom)
    }
}

// MARK: - Traceroute (manual, per host)

/// Streams traceroute output live. The protocol is chosen explicitly in the
/// window (ICMP by default — matches the ping we measure quality with; TCP 443
/// and plain UDP available for comparison). Raw output lines are shown as-is.
final class TracerouteRunner: ObservableObject {
    enum State: Equatable {
        case idle
        case running
        case done(hops: Int, seconds: Double)
        case failed(String)
    }

    @Published private(set) var lines: [String] = []
    @Published private(set) var state: State = .idle

    private var process: Process?
    private var startedAt: Date?
    private var currentHost = ""
    private var stopped = false
    private var pending = Data()
    private var masterHandle: FileHandle?
    private var slaveHandle: FileHandle?

    /// traceroute block-buffers stdio when piped, killing the live view —
    /// run it on a pseudo-terminal instead (line-buffered). Falls back to a
    /// plain Pipe when the PTY cannot be created.
    private func makePTY() -> (master: FileHandle, slave: FileHandle)? {
        let masterFD = posix_openpt(O_RDWR | O_NOCTTY)
        guard masterFD >= 0,
              grantpt(masterFD) == 0,
              unlockpt(masterFD) == 0,
              let name = ptsname(masterFD) else {
            if masterFD >= 0 { close(masterFD) }
            return nil
        }
        let slaveFD = open(name, O_RDWR | O_NOCTTY)
        guard slaveFD >= 0 else {
            close(masterFD)
            return nil
        }
        return (FileHandle(fileDescriptor: masterFD, closeOnDealloc: true),
                FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true))
    }

    private func closePTY() {
        masterHandle?.readabilityHandler = nil
        masterHandle?.closeFile()
        masterHandle = nil
        slaveHandle?.closeFile()
        slaveHandle = nil
    }

    func start(host: String) {
        terminate()
        lines = []
        pending = Data()
        stopped = false
        startedAt = Date()
        currentHost = host
        state = .running

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/traceroute")
        process.arguments = ["-I", "-w", "2", "-q", "1", "-m", "64", host]
        var readHandle: FileHandle
        if let pty = makePTY() {
            masterHandle = pty.master
            slaveHandle = pty.slave
            process.standardOutput = pty.slave
            readHandle = pty.master
        } else {
            let pipe = Pipe()
            process.standardOutput = pipe
            readHandle = pipe.fileHandleForReading
        }
        process.standardError = Pipe()
        self.process = process

        readHandle.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            self.pending.append(chunk)
            var newLines: [String] = []
            while let newline = self.pending.firstIndex(of: 0x0A) {
                let lineData = self.pending[self.pending.startIndex..<newline]
                self.pending.removeSubrange(self.pending.startIndex...newline)
                if var line = String(data: Data(lineData), encoding: .utf8) {
                    if line.last == "\r" { line.removeLast() } // PTY CRLF
                    newLines.append(line)
                }
            }
            guard !newLines.isEmpty else { return }
            DispatchQueue.main.async {
                self.lines.append(contentsOf: newLines)
            }
        }

        do {
            try process.run()
        } catch {
            readHandle.readabilityHandler = nil
            closePTY()
            self.process = nil
            state = .failed("не удалось запустить traceroute: \(error.localizedDescription)")
            return
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            process.waitUntilExit()
            DispatchQueue.main.async {
                // Ignore a stale run finished after «Заново» restarted things.
                guard let self, self.process === process else { return }
                self.finish()
            }
        }
    }

    /// «Заново»: drop everything and trace the current host from scratch.
    func restart() {
        guard !currentHost.isEmpty else { return }
        start(host: currentHost)
    }

    /// User «Стоп» or window close: kill the process, keep collected lines.
    func stop() {
        terminate()
    }

    func terminate() {
        stopped = true
        if let process, process.isRunning { process.terminate() }
    }

    /// Lines that look like hop entries (start with a hop number).
    private var hopLines: [String] {
        lines.filter { $0.drop(while: { $0 == " " }).first?.isNumber == true }
    }

    /// Current hop count — for the live «выполняется… хоп N» status.
    var currentHopCount: Int { hopLines.count }

    private func finish() {
        closePTY()
        guard state == .running else { return }
        let elapsed = Date().timeIntervalSince(startedAt ?? Date())
        if stopped {
            state = .failed("остановлено")
        } else if let status = process?.terminationStatus, status == 0 {
            state = .done(hops: hopLines.count, seconds: elapsed)
        } else {
            state = .failed("traceroute завершился с кодом \(process?.terminationStatus ?? -1)")
        }
        process = nil
    }
}

/// Manual hop-IP lookups via https://ipinfo.io/<ip>/json, cached per window
/// session; shares the IpinfoBudget with the region watcher.
final class HopLookupService: ObservableObject {
    enum LookupResult: Equatable {
        case loading
        case info(String)
        case noData
        case limitReached
    }

    @Published private(set) var results: [String: LookupResult] = [:]

    private let session: URLSession
    private var tasks: [String: URLSessionDataTask] = [:]
    private var cache: [String: String] = [:]

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        session = URLSession(configuration: config)
    }

    func toggle(ip: String) {
        if let cached = cache[ip] {
            results[ip] = .info(cached) // no network for a known IP
            return
        }
        guard results[ip] != .loading else { return }
        if IpinfoBudget.isExhausted {
            results[ip] = .limitReached
            return
        }
        results[ip] = .loading
        IpinfoBudget.spend()
        var request = URLRequest(url: URL(string: "https://ipinfo.io/\(ip)/json")!)
        request.timeoutInterval = 8
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let ok = error == nil && (200..<300).contains(statusCode)
            DispatchQueue.main.async {
                guard let self else { return }
                self.tasks[ip] = nil
                if ok, let data,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let country = json["country"] as? String {
                    let flag = GeoWatcher.flagEmoji(forCountryCode: country) ?? "🌐"
                    let city = json["city"] as? String ?? ""
                    let region = json["region"] as? String ?? ""
                    let org = json["org"] as? String ?? ""
                    let text = "\(flag) \(country) · \(city), \(region) · \(org)"
                    self.cache[ip] = text
                    self.results[ip] = .info(text)
                } else {
                    // Retry: click again (the failed result is not cached).
                    self.results[ip] = .noData
                }
            }
        }
        task.resume()
        tasks[ip] = task
    }

    /// Cancel in-flight lookups (window closed).
    func cancelAll() {
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
    }

    /// «Заново»: forget cached details so stale flags don't hang around.
    func clear() {
        cancelAll()
        results = [:]
        cache = [:]
    }
}

/// Traceroute output window content: live monospaced log + status/stop bar.
struct TracerouteView: View {
    @ObservedObject var runner: TracerouteRunner
    @ObservedObject var lookup: HopLookupService

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(runner.lines.indices, id: \.self) { index in
                            hopRow(runner.lines[index])
                                .id(index)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: runner.lines.count) { _, _ in
                    if let last = runner.lines.indices.last {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
            }
            Divider()
            Text("Путь глазами ICMP с этой машины; при активном VPN пакеты инкапсулируются — первые хопы (туннель 10.x/100.64.x vs роутер 192.168.x.x) показывают реальный маршрут.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.top, 6)
            Divider()
            HStack {
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if runner.state == .running {
                    Button("Стоп") { runner.stop() }
                }
                Button("Заново") {
                    lookup.clear()
                    runner.restart()
                }
                .disabled(runner.state == .idle)
            }
            .padding(8)
        }
        .frame(minWidth: 480, minHeight: 320)
    }

    /// A hop line with an extractable IP is clickable and expands into a
    /// detail line below it on lookup; lines like " * * *" are plain text.
    @ViewBuilder
    private func hopRow(_ line: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let ip = Self.ipAddress(in: line) {
                Button {
                    lookup.toggle(ip: ip)
                } label: {
                    Text(line)
                        .font(.custom("Menlo", size: 11))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Информация об IP")
                if let result = lookup.results[ip] {
                    Text(detailText(result))
                        .font(.custom("Menlo", size: 10))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 14)
                        .padding(.bottom, 2)
                }
            } else {
                Text(line)
                    .font(.custom("Menlo", size: 11))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func detailText(_ result: HopLookupService.LookupResult) -> String {
        switch result {
        case .loading:
            return "загрузка…"
        case .info(let text):
            return text
        case .noData:
            return "нет данных (клик — повторить)"
        case .limitReached:
            return "лимит ipinfo исчерпан до завтра"
        }
    }

    /// First IPv4 address in the line, if any (manual scan: 3 dots, digits).
    private static func ipAddress(in line: String) -> String? {
        let chars = Array(line)
        guard !chars.isEmpty else { return nil }
        for start in chars.indices {
            guard chars[start].isNumber else { continue }
            var end = start
            var dots = 0
            while end < chars.count, chars[end].isNumber || chars[end] == ".", end - start < 15 {
                if chars[end] == "." { dots += 1 }
                end += 1
            }
            let candidate = String(chars[start..<end])
            if dots == 3, !candidate.hasSuffix("."), !candidate.contains("..") {
                return candidate
            }
        }
        return nil
    }

    private var statusText: String {
        switch runner.state {
        case .idle:
            return ""
        case .running:
            return "выполняется… хоп \(runner.currentHopCount)"
        case .done(let hops, let seconds):
            return "готово (\(hops) хопов, \(String(format: "%.1f", seconds)) с)"
        case .failed(let message):
            return "ошибка: \(message)"
        }
    }
}

// MARK: - App bootstrap

final class AppDelegate: NSObject, NSApplicationDelegate {
    var controller: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Accessory apps have no menu bar, so TextField key equivalents
        // (Cmd+C/V/X/Z/A) have nothing to dispatch through — install a main
        // menu with the standard Edit selectors. It never shows visually.
        NSApp.mainMenu = Self.buildMainMenu()
        controller = StatusItemController()
    }

    private static func buildMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        // First item is mandatory; the app-level submenu with Quit.
        let appMenuItem = NSMenuItem(title: "PingBar", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "PingBar")
        appMenu.addItem(NSMenuItem.separator())
        let quit = NSMenuItem(title: "Завершить PingBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenu.addItem(quit)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu with standard selectors — AppKit routes them to the
        // first responder (the field editor of the focused text field).
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        let items: [(String, String, String)] = [
            ("Undo", "undo:", "z"),
            ("Redo", "redo:", "Z"),
            ("Cut", "cut:", "x"),
            ("Copy", "copy:", "c"),
            ("Paste", "paste:", "v"),
            ("Select All", "selectAll:", "a"),
        ]
        for (title, action, key) in items {
            let item = NSMenuItem(title: title, action: Selector(action), keyEquivalent: key)
            editMenu.addItem(item)
        }
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        return mainMenu
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
