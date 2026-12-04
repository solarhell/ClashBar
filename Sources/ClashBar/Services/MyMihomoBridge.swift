import Foundation
import Network
import SystemConfiguration
import UserNotifications

enum MyMihomoBridge {
    static let daemonID = UUID(uuidString: "00000000-0000-4000-8000-6D796D69686F")!
    static let daemonName = "mymihomo (Local)"

    static var baseDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("mymihomo", isDirectory: true)
    }

    static var configURL: URL {
        self.baseDirectory.appendingPathComponent("config.yaml")
    }

    static var mhmURL: URL {
        self.baseDirectory.appendingPathComponent("mhm")
    }

    static func mhmPath() -> String? {
        let path = self.mhmURL.path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    static func isManagedLocalDaemon(_ target: MachineTarget) -> Bool {
        if case let .remote(machine) = target {
            return machine.id == self.daemonID
        }
        return false
    }

    static func discoverLocalExternalMachine() -> RemoteMachine? {
        guard let text = try? String(contentsOf: self.configURL, encoding: .utf8) else {
            return nil
        }

        var host = "127.0.0.1"
        var port = 9090
        var secret: String?

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if line.first?.isWhitespace == true { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") || trimmed.isEmpty { continue }

            if trimmed.hasPrefix("external-controller:") {
                let rawValue = trimmed
                    .dropFirst("external-controller:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if let colon = rawValue.lastIndex(of: ":") {
                    let h = String(rawValue[..<colon]).trimmingCharacters(in: .whitespaces)
                    let pStr = String(rawValue[rawValue.index(after: colon)...])
                    if !h.isEmpty { host = h }
                    if let parsedPort = Int(pStr), (1...65535).contains(parsedPort) { port = parsedPort }
                }
            } else if trimmed.hasPrefix("secret:") {
                let rawSecret = trimmed
                    .dropFirst("secret:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if !rawSecret.isEmpty {
                    secret = rawSecret
                }
            }
        }

        return RemoteMachine(
            id: self.daemonID,
            name: self.daemonName,
            host: host,
            port: port,
            secret: secret,
            useHTTPS: false)
    }

    static func runMhmSysproxy(enabled: Bool) async throws {
        guard let mhm = self.mhmPath() else {
            throw SystemProxyServiceError.helperNotBundled
        }
        let arg = enabled ? "on" : "off"
        let (code, stdoutText, stderrText) = try await self.runCommand(executable: mhm, arguments: ["sysproxy", arg])
        guard code == 0 else {
            let errDetail = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            let outDetail = stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = errDetail.isEmpty ? outDetail : errDetail
            throw SystemProxyServiceError.helperOperationFailed(detail.isEmpty ? "mhm sysproxy \(arg) exited \(code)" : detail)
        }
    }

    static func runMhmReload() async throws -> String {
        try await self.runMhm(["reload"])
    }

    static func runMhmUI() async throws {
        _ = try await self.runMhm(["ui"])
    }

    private static func runMhm(_ arguments: [String]) async throws -> String {
        guard let mhm = self.mhmPath() else {
            throw NSError(
                domain: "MyMihomoBridge",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "mhm CLI not found at \(self.mhmURL.path)"])
        }
        let (code, stdoutText, stderrText) = try await self.runCommand(executable: mhm, arguments: arguments)
        let outTrimmed = stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code == 0 else {
            let errTrimmed = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = errTrimmed.isEmpty ? outTrimmed : errTrimmed
            let cmdName = arguments.joined(separator: " ")
            throw NSError(
                domain: "MyMihomoBridge",
                code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: detail.isEmpty ? "mhm \(cmdName) exited \(code)" : detail])
        }
        return outTrimmed
    }

    static func readScutilSystemProxy() async -> (enabled: Bool, display: String?) {
        if let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] {
            return self.parseProxySettingsDictionary(dict)
        }
        guard let (code, stdoutText, _) = try? await self.runCommand(executable: "/usr/sbin/scutil", arguments: ["--proxy"]),
              code == 0
        else {
            return (false, nil)
        }
        return self.parseScutilProxyOutput(stdoutText)
    }

    static func parseProxySettingsDictionary(_ dict: [String: Any]) -> (enabled: Bool, display: String?) {
        if let top = self.extractEnabledProxyDisplay(from: dict, scope: nil) {
            return (true, top)
        }
        if let scoped = dict["__SCOPED__"] as? [String: [String: Any]] {
            for iface in scoped.keys.sorted() {
                if let subDict = scoped[iface],
                   let hit = self.extractEnabledProxyDisplay(from: subDict, scope: iface)
                {
                    return (true, hit)
                }
            }
        }
        if let supplemental = dict["__SUPPLEMENTAL__"] as? [[String: Any]] {
            for subDict in supplemental {
                let domain = (subDict["__MATCH_DOMAIN__"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let hit = self.extractEnabledProxyDisplay(from: subDict, scope: domain) {
                    return (true, hit)
                }
            }
        }
        return (false, nil)
    }

    private static func extractEnabledProxyDisplay(from dict: [String: Any], scope: String?) -> String? {
        func boolFlag(_ key: String) -> Bool {
            (dict[key] as? Int ?? (dict[key] as? NSNumber)?.intValue ?? 0) == 1
        }
        func strVal(_ key: String) -> String? {
            let v = (dict[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (v?.isEmpty == false) ? v : nil
        }
        func portVal(_ key: String) -> String? {
            if let num = dict[key] as? Int, num > 0 { return String(num) }
            if let num = (dict[key] as? NSNumber)?.intValue, num > 0 { return String(num) }
            return strVal(key)
        }

        let httpOn = boolFlag("HTTPEnable")
        let httpsOn = boolFlag("HTTPSEnable")
        let socksOn = boolFlag("SOCKSEnable")
        let pacOn = boolFlag("ProxyAutoConfigEnable")
        guard httpOn || httpsOn || socksOn || pacOn else { return nil }

        let suffix = scope.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
        if httpOn || httpsOn || socksOn {
            let host = (httpOn ? strVal("HTTPProxy") : nil)
                ?? (httpsOn ? strVal("HTTPSProxy") : nil)
                ?? (socksOn ? strVal("SOCKSProxy") : nil)
                ?? strVal("HTTPProxy") ?? strVal("HTTPSProxy") ?? strVal("SOCKSProxy")
            let port = (httpOn ? portVal("HTTPPort") : nil)
                ?? (httpsOn ? portVal("HTTPSPort") : nil)
                ?? (socksOn ? portVal("SOCKSPort") : nil)
                ?? portVal("HTTPPort") ?? portVal("HTTPSPort") ?? portVal("SOCKSPort")
            if let host, let port {
                return "\(host):\(port)\(suffix)"
            }
            return suffix.isEmpty ? nil : suffix.trimmingCharacters(in: .whitespaces)
        }
        let pacURL = strVal("ProxyAutoConfigURLString")
        let base = pacURL.map { "PAC (\($0))" } ?? "PAC"
        return "\(base)\(suffix)"
    }

    static func parseScutilProxyOutput(_ stdoutText: String) -> (enabled: Bool, display: String?) {
        var httpEnabled = false
        var httpsEnabled = false
        var socksEnabled = false
        var pacEnabled = false
        var httpHost: String?
        var httpPort: String?
        var httpsHost: String?
        var httpsPort: String?
        var socksHost: String?
        var socksPort: String?
        var pacURL: String?

        for rawLine in stdoutText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("HTTPEnable : 1") { httpEnabled = true }
            else if line.hasPrefix("HTTPSEnable : 1") { httpsEnabled = true }
            else if line.hasPrefix("SOCKSEnable : 1") { socksEnabled = true }
            else if line.hasPrefix("ProxyAutoConfigEnable : 1") { pacEnabled = true }
            else if line.hasPrefix("HTTPProxy : ") {
                httpHost = String(line.dropFirst("HTTPProxy : ".count)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("HTTPPort : ") {
                httpPort = String(line.dropFirst("HTTPPort : ".count)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("HTTPSProxy : ") {
                httpsHost = String(line.dropFirst("HTTPSProxy : ".count)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("HTTPSPort : ") {
                httpsPort = String(line.dropFirst("HTTPSPort : ".count)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("SOCKSProxy : ") {
                socksHost = String(line.dropFirst("SOCKSProxy : ".count)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("SOCKSPort : ") {
                socksPort = String(line.dropFirst("SOCKSPort : ".count)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("ProxyAutoConfigURLString : ") {
                pacURL = String(line.dropFirst("ProxyAutoConfigURLString : ".count)).trimmingCharacters(in: .whitespaces)
            }
        }

        let explicitEnabled = httpEnabled || httpsEnabled || socksEnabled
        if explicitEnabled {
            let host = (httpEnabled ? httpHost : nil) ?? (httpsEnabled ? httpsHost : nil) ?? (socksEnabled ? socksHost : nil)
                ?? httpHost ?? httpsHost ?? socksHost
            let port = (httpEnabled ? httpPort : nil) ?? (httpsEnabled ? httpsPort : nil) ?? (socksEnabled ? socksPort : nil)
                ?? httpPort ?? httpsPort ?? socksPort
            let display = (host != nil && port != nil) ? "\(host!):\(port!)" : nil
            return (true, display)
        }
        if pacEnabled {
            let display = (pacURL?.isEmpty == false) ? "PAC (\(pacURL!))" : "PAC"
            return (true, display)
        }
        return (false, nil)
    }

    static func postLocalNotification(title: String, body: String) async {
        if Bundle.main.bundleURL.pathExtension == "app" {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                let content = UNMutableNotificationCenterContent(title: title, body: body)
                let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                if (try? await center.add(request)) != nil {
                    return
                }
            }
        }

        let escapedTitle = title.replacingOccurrences(of: "\"", with: "\\\"")
        let escapedBody = body.replacingOccurrences(of: "\"", with: "\\\"")
        let script = "display notification \"\(escapedBody)\" with title \"\(escapedTitle)\""
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            try? proc.run()
        }
    }

    static func resolveLeafNode(groups: [ProxyGroup], groupName: String = "PROXY") -> String? {
        let lookup = Dictionary(uniqueKeysWithValues: groups.map { ($0.name, $0) })
        var current = groupName
        var visited: Set<String> = []
        while visited.insert(current).inserted,
              let group = lookup[current],
              let next = group.now,
              !next.isEmpty
        {
            current = next
            if lookup[next] == nil {
                return next
            }
        }
        return current == groupName ? nil : current
    }

    private static func runCommand(
        executable: String,
        arguments: [String]) async throws -> (code: Int32, stdout: String, stderr: String)
    {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                    let group = DispatchGroup()
                    nonisolated(unsafe) var errData = Data()
                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }
                    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    group.wait()
                    proc.waitUntilExit()
                    let outStr = String(data: outData, encoding: .utf8) ?? ""
                    let errStr = String(data: errData, encoding: .utf8) ?? ""
                    continuation.resume(returning: (proc.terminationStatus, outStr, errStr))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

@MainActor
final class ExitIPNotificationMonitor {
    static let shared = ExitIPNotificationMonitor()

    private struct ExitIPSnapshot: Equatable {
        let ip: String
        let country: String
        let city: String
    }

    private struct IPInfoPayload: Decodable {
        let ip: String?
        let country: String?
        let city: String?
    }

    private struct IPSBPayload: Decodable {
        let ip: String?
        let countryCode: String?
        let country: String?
        let city: String?

        private enum CodingKeys: String, CodingKey {
            case ip
            case countryCode = "country_code"
            case country
            case city
        }
    }

    private var started = false
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.solarhell.clashbar.exitip.path", qos: .utility)
    private var lastObservedLeaf: String?
    private var lastSnapshot: ExitIPSnapshot?
    private var debounceTask: Task<Void, Never>?
    private var hasNotifiedPathBaseline = false

    private init() {}

    func start() {
        guard !self.started else { return }
        self.started = true

        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self else { return }
                if !self.hasNotifiedPathBaseline {
                    self.hasNotifiedPathBaseline = true
                }
                self.scheduleProbe(delayNanoseconds: 2_000_000_000)
            }
        }
        monitor.start(queue: self.pathQueue)
        self.pathMonitor = monitor
        self.scheduleProbe(delayNanoseconds: 1_500_000_000)
    }

    func observeProxyLeaf(_ leaf: String?) {
        guard self.started, let leaf, !leaf.isEmpty else { return }
        if self.lastObservedLeaf == nil {
            self.lastObservedLeaf = leaf
            return
        }
        guard leaf != self.lastObservedLeaf else { return }
        self.lastObservedLeaf = leaf
        self.scheduleProbe(delayNanoseconds: 1_200_000_000)
    }

    private func scheduleProbe(delayNanoseconds: UInt64) {
        self.debounceTask?.cancel()
        self.debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            } catch {
                return
            }
            await self?.checkExitIPNow()
        }
    }

    private func checkExitIPNow() async {
        guard let snapshot = await Self.fetchCurrentExitIP() else { return }
        defer { self.lastSnapshot = snapshot }
        guard let previous = self.lastSnapshot, previous.ip != snapshot.ip else { return }

        let loc = [snapshot.country, snapshot.city].filter { !$0.isEmpty }.joined(separator: " ")
        let locPart = loc.isEmpty ? "" : " (\(loc))"
        let leafPart = self.lastObservedLeaf.map { " · 节点: \($0)" } ?? ""
        let body = "\(snapshot.ip)\(locPart)\(leafPart)"
        await self.sendNotification(title: "mihomo 出口 IP 已变化", body: body)
    }

    private static func fetchCurrentExitIP() async -> ExitIPSnapshot? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.connectionProxyDictionary = [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": 7897,
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": 7897,
        ]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        if let url = URL(string: "https://ipinfo.io/json"),
           let (data, resp) = try? await session.data(from: url),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let parsed = try? JSONDecoder().decode(IPInfoPayload.self, from: data),
           let ip = parsed.ip, !ip.isEmpty
        {
            return ExitIPSnapshot(ip: ip, country: parsed.country ?? "", city: parsed.city ?? "")
        }

        if let url = URL(string: "https://api.ip.sb/geoip"),
           let (data, resp) = try? await session.data(from: url),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let parsed = try? JSONDecoder().decode(IPSBPayload.self, from: data),
           let ip = parsed.ip, !ip.isEmpty
        {
            return ExitIPSnapshot(
                ip: ip,
                country: parsed.countryCode ?? parsed.country ?? "",
                city: parsed.city ?? "")
        }

        return nil
    }

    private func sendNotification(title: String, body: String) async {
        await MyMihomoBridge.postLocalNotification(title: title, body: body)
    }
}

@MainActor
final class SystemProxyChangeMonitor {
    static let shared = SystemProxyChangeMonitor()

    private var started = false
    private var store: SCDynamicStore?
    private let queue = DispatchQueue(label: "com.solarhell.clashbar.sysproxy.store", qos: .utility)
    private var debounceTask: Task<Void, Never>?
    private var onChange: (@MainActor () -> Void)?

    private init() {}

    func start(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        guard !self.started else { return }
        self.started = true

        var context = SCDynamicStoreContext(
            version: 0,
            info: nil,
            retain: nil,
            release: nil,
            copyDescription: nil)
        guard let store = SCDynamicStoreCreate(
            nil,
            "com.solarhell.clashbar.sysproxy" as CFString,
            { _, _, _ in
                Task { @MainActor in
                    SystemProxyChangeMonitor.shared.scheduleChangeCallback()
                }
            },
            &context)
        else {
            return
        }

        let keys = ["State:/Network/Global/Proxies"] as CFArray
        SCDynamicStoreSetNotificationKeys(store, keys, nil)
        SCDynamicStoreSetDispatchQueue(store, self.queue)
        self.store = store
    }

    private func scheduleChangeCallback() {
        self.debounceTask?.cancel()
        self.debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            self?.onChange?()
        }
    }
}

private func UNMutableNotificationCenterContent(title: String, body: String) -> UNMutableNotificationContent {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    return content
}
