import SwiftUI
import Network
import AppKit
import CFNetwork
import Darwin

@main
struct PinlocApp: App {
    @StateObject private var vm = IPViewModel()

    var body: some Scene {
        MenuBarExtra {
            BentoPopoverView(vm: vm)
        } label: {
            Text(vm.menuBarTitle)
                .monospacedDigit()
        }
        .menuBarExtraStyle(.window)
    }
}

struct GeoLocationInfo: Sendable {
    let ip: String
    let city: String
    let countryCode: String
    let isp: String
    let timezone: String
}

final class TCPPingProbe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "pinloc.tcp.ping")
    private let lock = NSLock()
    private var connection: NWConnection?
    private var finished = false

    func measure(host: String = "1.1.1.1", port: UInt16 = 443, timeout: TimeInterval = 3.0) async -> Int? {
        await withCheckedContinuation { continuation in
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                continuation.resume(returning: nil)
                return
            }
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            lock.lock()
            self.connection = conn
            lock.unlock()
            let start = CFAbsoluteTimeGetCurrent()

            let finish: (Int?) -> Void = { [weak self] ms in
                guard let self else { return }
                self.lock.lock()
                guard !self.finished else { self.lock.unlock(); return }
                self.finished = true
                let activeConn = self.connection
                self.connection = nil
                self.lock.unlock()
                activeConn?.cancel()
                continuation.resume(returning: ms)
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(max(1, Int(((CFAbsoluteTimeGetCurrent() - start) * 1000).rounded())))
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }
}

@MainActor
final class IPViewModel: ObservableObject {
    @Published var ip: String = "—"
    @Published var city: String = "Loading..."
    @Published var countryCode: String = ""
    @Published var isp: String = "Checking..."
    @Published var timezone: String = ""
    @Published var pingMs: Int? = nil
    @Published var isOnline: Bool = true
    @Published var isLoading: Bool = false
    @Published var isVPNActive: Bool = false
    @Published var justCopied: Bool = false
    @Published var homeBannerMessage: String? = nil

    @AppStorage("compactMenuBar") var compactMenuBar: Bool = true
    @AppStorage("homeCity") private var homeCity: String = ""
    @AppStorage("homeCountry") private var homeCountry: String = ""

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "pinloc.network.monitor")
    private var transitionTask: Task<Void, Never>?
    private var periodicTask: Task<Void, Never>?
    private var vpnWatcherTask: Task<Void, Never>?
    private var hasReceivedFirstPath = false
    private var requestGeneration: Int = 0
    private var lastTunnelOrProxyState: Bool = false

    init() {
        lastTunnelOrProxyState = Self.hasActiveVPNOrProxy()
        startMonitoring()
        startVPNStateWatcher()
        Task { await refreshWithRetries(maxAttempts: 3) }

        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 600_000_000_000)
                guard !Task.isCancelled else { break }
                await self?.refreshWithRetries(maxAttempts: 2)
            }
        }
    }

    var flagEmoji: String {
        let upper = countryCode.uppercased()
        guard upper.count == 2 else { return "🌍" }
        var scalars = String.UnicodeScalarView()
        for scalar in upper.unicodeScalars {
            guard scalar.value >= 65 && scalar.value <= 90,
                  let flagScalar = UnicodeScalar(127397 + scalar.value) else { return "🌍" }
            scalars.append(flagScalar)
        }
        return String(scalars)
    }

    var shortCityCode: String {
        let letters = city.filter(\.isLetter)
        if letters.count >= 3 && city != "Loading..." && city != "Unknown" {
            return String(letters.prefix(3)).uppercased()
        }
        return countryCode.isEmpty ? "NET" : countryCode.uppercased()
    }

    var countryFullName: String {
        guard !countryCode.isEmpty else { return "" }
        return Locale.current.localizedString(forRegionCode: countryCode) ?? countryCode
    }

    var locationLine: String {
        if !isOnline { return "Offline" }
        return countryFullName.isEmpty ? city : "\(city), \(countryFullName)"
    }

    var globeSymbolName: String {
        if timezone.hasPrefix("America") { return "globe.americas.fill" }
        if timezone.hasPrefix("Asia") || timezone.hasPrefix("Australia") || timezone.hasPrefix("Pacific") {
            return "globe.asia.australia.fill"
        }
        return "globe.europe.africa.fill"
    }

    var menuBarTitle: String {
        if !isOnline { return "☁️ OFF" }
        return compactMenuBar ? "\(flagEmoji) \(shortCityCode)" : "\(flagEmoji) \(shortCityCode) · \(ip)"
    }

    var hasSavedHome: Bool { !homeCity.isEmpty || !homeCountry.isEmpty }

    var statusTitle: String {
        if !isOnline { return "Offline" }
        if isVPNActive { return "VPN: Active" }
        return hasSavedHome ? "At Home" : "Direct Net"
    }

    private func startMonitoring() {
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.hasReceivedFirstPath {
                    self.hasReceivedFirstPath = true
                    return
                }
                self.scheduleNetworkTransitionRefresh()
            }
        }
        monitor.start(queue: monitorQueue)
    }

    private func startVPNStateWatcher() {
        vpnWatcherTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard let self, !Task.isCancelled else { break }
                let currentVPN = Self.hasActiveVPNOrProxy()
                if currentVPN != self.lastTunnelOrProxyState {
                    self.lastTunnelOrProxyState = currentVPN
                    self.scheduleNetworkTransitionRefresh()
                }
            }
        }
    }

    private func scheduleNetworkTransitionRefresh() {
        transitionTask?.cancel()
        transitionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshWithRetries(maxAttempts: 4)
        }
    }

    func refresh() async {
        await refreshWithRetries(maxAttempts: 3)
    }

    func refreshWithRetries(maxAttempts: Int) async {
        requestGeneration += 1
        let gen = requestGeneration
        isLoading = true
        defer { if gen == requestGeneration { isLoading = false } }

        let retryDelays: [UInt64] = [0, 1_500_000_000, 3_000_000_000, 4_500_000_000]

        for attempt in 0..<maxAttempts {
            if Task.isCancelled || gen != requestGeneration { return }
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: retryDelays[min(attempt, retryDelays.count - 1)])
                if Task.isCancelled || gen != requestGeneration { return }
            }

            async let ipFetch = fetchGeoLocationFreshSession()
            async let pingFetch = TCPPingProbe().measure()
            let (info, measuredPing) = await (ipFetch, pingFetch)

            if gen != requestGeneration { return }

            if let info {
                isOnline = true
                ip = info.ip
                city = info.city
                countryCode = info.countryCode
                isp = info.isp
                timezone = info.timezone
                pingMs = measuredPing
                updateVPNStatus()
                return
            }
        }

        if gen == requestGeneration {
            isOnline = false
            pingMs = nil
            isVPNActive = false
        }
    }

    func refreshPingOnly() async {
        let measured = await TCPPingProbe().measure()
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { pingMs = measured }
    }

    private func fetchGeoLocationFreshSession() async -> GeoLocationInfo? {
        let endpoints = [
            "https://ipinfo.io/json",
            "https://ipwho.is/",
            "https://api.ip.sb/geoip",
            "https://ipapi.co/json/"
        ]

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.5
        config.timeoutIntervalForResource = 6.0
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        for endpoint in endpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

            if let (data, response) = try? await session.data(for: request),
               let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode),
               let parsed = Self.parseGeoJSON(data) {
                return parsed
            }
        }
        return nil
    }

    private static func parseGeoJSON(_ data: Data) -> GeoLocationInfo? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ip = json["ip"] as? String, !ip.isEmpty else { return nil }
        if let success = json["success"] as? Bool, !success { return nil }

        let city = (json["city"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let country = (json["country_code"] as? String) ?? (json["country"] as? String) ?? ""
        let rawOrg = (json["org"] as? String)
            ?? (json["organization"] as? String)
            ?? (json["isp"] as? String)
            ?? ((json["connection"] as? [String: Any])?["isp"] as? String)
        let tz = (json["timezone"] as? String)
            ?? ((json["timezone"] as? [String: Any])?["id"] as? String)
            ?? ""

        return GeoLocationInfo(
            ip: ip,
            city: (city?.isEmpty == false) ? city! : "Unknown",
            countryCode: country,
            isp: cleanISPName(rawOrg),
            timezone: tz
        )
    }

    private func updateVPNStatus() {
        let vpnInterfaceFound = Self.hasActiveVPNOrProxy()
        let awayFromSavedHome = hasSavedHome && (city != homeCity || countryCode != homeCountry)
        withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) {
            isVPNActive = vpnInterfaceFound || awayFromSavedHome
        }
    }

    func toggleHomeBaseline() {
        guard isOnline, city != "Loading..." else { return }
        if hasSavedHome && city == homeCity && countryCode == homeCountry {
            homeCity = ""
            homeCountry = ""
            showHomeHint("Home cleared")
        } else {
            homeCity = city
            homeCountry = countryCode
            showHomeHint("Home set: \(city)")
        }
        updateVPNStatus()
    }

    private func showHomeHint(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { homeBannerMessage = text }
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            withAnimation(.easeOut(duration: 0.25)) {
                if homeBannerMessage == text { homeBannerMessage = nil }
            }
        }
    }

    func copyIP() {
        guard ip != "—" else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip, forType: .string)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.6)) { justCopied = true }
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) { justCopied = false }
        }
    }

    private static func cleanISPName(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "Unknown ISP" }
        let parts = raw.split(separator: " ", maxSplits: 1)
        if parts.count == 2, parts[0].hasPrefix("AS"), parts[0].dropFirst(2).allSatisfy(\.isNumber) {
            return String(parts[1])
        }
        return raw
    }

    private static func hasActiveVPNOrProxy() -> Bool {
        if let dict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            if let http = dict["HTTPEnable"] as? Int, http == 1 { return true }
            if let https = dict["HTTPSEnable"] as? Int, https == 1 { return true }
            if let socks = dict["SOCKSEnable"] as? Int, socks == 1 { return true }
            if let pac = dict["ProxyAutoConfigEnable"] as? Int, pac == 1 { return true }
        }

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name).lowercased()
                if name.hasPrefix("ppp") || name.hasPrefix("ipsec") || name.hasPrefix("tun") || name.hasPrefix("tap") {
                    return true
                }
                if name.hasPrefix("utun") {
                    var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                        let ipStr = String(cString: buffer)
                        if !ipStr.hasPrefix("127.") && !ipStr.hasPrefix("169.254.") {
                            return true
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return false
    }
}

struct BentoPopoverView: View {
    @ObservedObject var vm: IPViewModel

    var body: some View {
        VStack(spacing: 11) {
            HStack(spacing: 11) {
                locationTile
                vpnTile
            }
            ipHeroTile
            HStack(spacing: 11) {
                ispTile
                pingTile
            }
            footerBar
        }
        .padding(14)
        .frame(width: 332)
        .background(
            LinearGradient(
                colors: [Color(hex: 0xFFF4E6), Color(hex: 0xFDEAF4), Color(hex: 0xEFEAFF), Color(hex: 0xE6F7FF)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .preferredColorScheme(.light)
        .onAppear { Task { await vm.refresh() } }
    }

    private var locationTile: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(hex: 0xA8E6CF), Color(hex: 0x7EC8E3)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 46, height: 46)
                    .shadow(color: Color(hex: 0x7EC8E3).opacity(0.35), radius: 6, y: 3)
                Image(systemName: vm.globeSymbolName)
                    .font(.system(size: 24))
                    .foregroundStyle(.white)
            }
            HStack(spacing: 4) {
                Text(vm.locationLine)
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color(hex: 0x2B2D42))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if vm.isOnline {
                    Text(vm.flagEmoji).font(.system(size: 13))
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 102)
        .padding(10)
        .bentoCard(topColor: Color(hex: 0xFFF8EE), bottomColor: Color(hex: 0xFFECD9), shadowColor: Color(hex: 0xF4B896))
    }

    private var vpnTile: some View {
        Button { vm.toggleHomeBaseline() } label: {
            VStack(spacing: 7) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(vm.isVPNActive ? Color(hex: 0xB8F0D4) : Color(hex: 0xE5DCFF))
                        .frame(width: 36, height: 36)
                    Image(systemName: vm.isVPNActive ? "lock.fill" : (vm.isOnline ? "house.fill" : "wifi.slash"))
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(vm.isVPNActive ? Color(hex: 0x1E7E53) : Color(hex: 0x5B4B9E))
                }
                Text(vm.homeBannerMessage ?? vm.statusTitle)
                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Color(hex: 0x2B2D42))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                ZStack(alignment: vm.isVPNActive ? .trailing : .leading) {
                    Capsule()
                        .fill(vm.isVPNActive ? Color(hex: 0x62C99A) : Color(hex: 0xC6BBE8))
                        .frame(width: 44, height: 22)
                    Circle()
                        .fill(.white)
                        .frame(width: 16, height: 16)
                        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                        .padding(3)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 102)
            .padding(10)
            .bentoCard(
                topColor: vm.isVPNActive ? Color(hex: 0xE9FDF3) : Color(hex: 0xF5F1FF),
                bottomColor: vm.isVPNActive ? Color(hex: 0xCEF6E3) : Color(hex: 0xE8E0FF),
                shadowColor: vm.isVPNActive ? Color(hex: 0x7ED4AE) : Color(hex: 0xB5A6E0)
            )
        }
        .buttonStyle(SquishyButtonStyle())
    }

    private var ipHeroTile: some View {
        ZStack {
            Image(systemName: "sparkle")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(hex: 0xF5A888))
                .offset(x: -116, y: 8)
            Image(systemName: "sparkle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(hex: 0x7DCFB6))
                .offset(x: 118, y: -14)
            Image(systemName: "sparkle")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Color(hex: 0xB8A1F8))
                .offset(x: 104, y: 12)
            VStack(spacing: 8) {
                Text("My IP:")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color(hex: 0x7A7F9A))
                Text(vm.ip)
                    .font(.system(size: 23, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color(hex: 0x1F2430))
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Button { vm.copyIP() } label: {
                    HStack(spacing: 6) {
                        Text(vm.justCopied ? "Copied!" : "Copy IP")
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                        Image(systemName: vm.justCopied ? "checkmark.circle.fill" : "doc.on.doc")
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(Color(hex: 0x1E5641))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 7)
                    .background(
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: vm.justCopied
                                        ? [Color(hex: 0x99F0C7), Color(hex: 0x73DFAD)]
                                        : [Color(hex: 0xC6F6E2), Color(hex: 0x9BEAD0)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .shadow(color: Color(hex: 0x67C9A3).opacity(0.45), radius: 5, y: 3)
                    )
                }
                .buttonStyle(SquishyButtonStyle())
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity)
        .bentoCard(topColor: Color(hex: 0xFFFFFF), bottomColor: Color(hex: 0xFFF0F6), shadowColor: Color(hex: 0xE6B8CE))
    }

    private var ispTile: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(hex: 0xDFD1FA))
                    .frame(width: 38, height: 38)
                Image(systemName: "wifi.router.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color(hex: 0x5E4B9E))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("ISP:")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(Color(hex: 0x7B7399))
                Text(vm.isp)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color(hex: 0x2B2D42))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 74)
        .bentoCard(topColor: Color(hex: 0xF8F3FF), bottomColor: Color(hex: 0xECE1FF), shadowColor: Color(hex: 0xC5B2EB))
    }

    private var pingTile: some View {
        Button { Task { await vm.refreshPingOnly() } } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ping:")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(hex: 0x5B7B94))
                    Text(vm.pingMs.map { "\($0)ms" } ?? "—")
                        .font(.system(size: 18, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color(hex: 0x1F2430))
                        .contentTransition(.numericText())
                }
                Spacer(minLength: 0)
                ZStack {
                    Circle()
                        .fill(
                            vm.pingMs == nil
                                ? Color(hex: 0xDCE8F2)
                                : (vm.pingMs! < 90 ? Color(hex: 0xFFE3D3) : Color(hex: 0xFFE9B8))
                        )
                        .frame(width: 34, height: 34)
                    Image(systemName: vm.pingMs == nil ? "zzz" : (vm.pingMs! < 90 ? "hand.thumbsup.fill" : "tortoise.fill"))
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(
                            vm.pingMs == nil
                                ? Color(hex: 0x6F879C)
                                : (vm.pingMs! < 90 ? Color(hex: 0xD96B43) : Color(hex: 0xB37412))
                        )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 74)
            .bentoCard(topColor: Color(hex: 0xEFF9FF), bottomColor: Color(hex: 0xD7F0FE), shadowColor: Color(hex: 0x99CCE8))
        }
        .buttonStyle(SquishyButtonStyle())
    }

    private var footerBar: some View {
        HStack {
            Button { vm.compactMenuBar.toggle() } label: {
                Label(
                    vm.compactMenuBar ? "Compact Bar" : "Full IP Bar",
                    systemImage: vm.compactMenuBar ? "rectangle.compress.vertical" : "rectangle.expand.vertical"
                )
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Color(hex: 0x5C6078))
            }
            .buttonStyle(.plain)
            Spacer()
            HStack(spacing: 12) {
                Button { Task { await vm.refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color(hex: 0x5C6078))
                        .rotationEffect(.degrees(vm.isLoading ? 360 : 0))
                        .animation(
                            vm.isLoading
                                ? .linear(duration: 0.8).repeatForever(autoreverses: false)
                                : .default,
                            value: vm.isLoading
                        )
                }
                .buttonStyle(.plain)
                Button { NSApplication.shared.terminate(nil) } label: {
                    Image(systemName: "power")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color(hex: 0x9E5B6B))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }
}

struct BentoCardModifier: ViewModifier {
    let topColor: Color
    let bottomColor: Color
    let shadowColor: Color

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [topColor, bottomColor],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(0.85), lineWidth: 1.2)
            )
            .shadow(color: shadowColor.opacity(0.28), radius: 7, x: 0, y: 4)
    }
}

extension View {
    func bentoCard(topColor: Color, bottomColor: Color, shadowColor: Color) -> some View {
        modifier(BentoCardModifier(topColor: topColor, bottomColor: bottomColor, shadowColor: shadowColor))
    }
}

struct SquishyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}
