import Foundation

struct DesktopPeer: Sendable, Equatable {
    let id: String
    let name: String
    let available: Bool
    let latencyMs: Int?
    let networkPath: String?
    let viewing: Bool
    let deviceType: String?
    let url: URL?
    let lan: [LANInterface]
    let lastSeen: Date?

    var primaryLAN: LANInterface? { lan.first }
    var canWake: Bool { !lan.isEmpty }

    init(
        id: String,
        name: String,
        available: Bool,
        latencyMs: Int? = nil,
        networkPath: String? = nil,
        viewing: Bool = false,
        deviceType: String? = nil,
        url: URL? = nil,
        lan: [LANInterface] = [],
        lastSeen: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.available = available
        self.latencyMs = latencyMs
        self.networkPath = networkPath
        self.viewing = viewing
        self.deviceType = deviceType
        self.url = url
        self.lan = lan
        self.lastSeen = lastSeen
    }
}

struct ReverseControlActive: Error {}

enum PeerDiscovery {
    private static let directSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    static func probeViewing(url: URL) async -> Bool? {
        let request = URLRequest(url: url.appendingPathComponent("api/device"),
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 1.5)
        guard let (data, response) = try? await directSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let dict = try? JSONObject.decode(data),
              dict["service"] as? String == "tailremote" else { return nil }
        return JSONObject.bool(dict, "viewing") ?? false
    }

    static func checkControlDirection(_ viewer: TSAccess.Node, switchDirection: Bool) async throws {
        guard ["macOS", "windows", "linux"].contains(viewer.OS), let url = viewer.url else { return }
        var request = URLRequest(url: url.appendingPathComponent("api/control-state"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        if switchDirection {
            request.httpMethod = "POST"
            request.setValue(url.absoluteString, forHTTPHeaderField: "Origin")
        }
        guard let (data, response) = try? await directSession.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let dict = try? JSONObject.decode(data),
              let viewing = JSONObject.bool(dict, "viewing") else { return }
        if viewing && !switchDirection {
            throw ReverseControlActive()
        }
    }

    private static func sortedPeers(_ peers: [DesktopPeer]) -> [DesktopPeer] {
        peers.insertionSorted {
            if $0.available != $1.available { return $0.available }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    @inline(never)
    private static func parseOnlinePeer(
        data: Data, response: URLResponse, node: TSAccess.Node, url: URL,
        cached: CachedPeerWOL?, latencyMs: Int
    ) -> DesktopPeer? {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let dict = try? JSONObject.decode(data),
              dict["service"] as? String == "tailremote",
              let name = dict["name"] as? String else { return nil }
        let viewing = JSONObject.bool(dict, "viewing") ?? false
        let deviceType = dict["deviceType"] as? String
        let lan = ((dict["lan"] as? [[String: Any]]) ?? []).compactMap(LANInterface.init(dictionary:))
        return DesktopPeer(id: node.ID, name: name, available: true,
                           latencyMs: latencyMs, networkPath: node.activeNetworkPath,
                           viewing: viewing, deviceType: deviceType, url: url,
                           lan: lan.isEmpty ? (cached?.lan ?? []) : lan)
    }

    static func parseRFC3339(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let b = Array(raw.utf8)
        guard b.count >= 20, b[4] == 45, b[7] == 45, (b[10] == 84 || b[10] == 116 || b[10] == 32),
              b[13] == 58, b[16] == 58 else { return nil }
        func num(_ i: Int, _ len: Int) -> Int? {
            guard i + len <= b.count else { return nil }
            var v = 0
            for k in i..<(i + len) {
                let d = Int(b[k]) - 48
                guard d >= 0 && d <= 9 else { return nil }
                v = v * 10 + d
            }
            return v
        }
        guard let year = num(0, 4), year >= 2000,
              let mon = num(5, 2), (1...12).contains(mon),
              let day = num(8, 2), (1...31).contains(day),
              let hour = num(11, 2), (0...23).contains(hour),
              let min = num(14, 2), (0...59).contains(min),
              let sec = num(17, 2), (0...60).contains(sec) else { return nil }
        var idx = 19
        if idx < b.count && b[idx] == 46 {
            idx += 1
            while idx < b.count && b[idx] >= 48 && b[idx] <= 57 { idx += 1 }
        }
        var tzOffset = 0
        guard idx < b.count else { return nil }
        if b[idx] == 90 || b[idx] == 122 {
            idx += 1
        } else if b[idx] == 43 || b[idx] == 45 {
            let sign = b[idx] == 43 ? 1 : -1
            guard idx + 6 <= b.count, b[idx + 3] == 58,
                  let tzh = num(idx + 1, 2), let tzm = num(idx + 4, 2) else { return nil }
            tzOffset = sign * (tzh * 3600 + tzm * 60)
            idx += 6
        } else {
            return nil
        }
        guard idx == b.count else { return nil }
        var t = tm()
        t.tm_year = Int32(year - 1900)
        t.tm_mon = Int32(mon - 1)
        t.tm_mday = Int32(day)
        t.tm_hour = Int32(hour)
        t.tm_min = Int32(min)
        t.tm_sec = Int32(sec)
        let epoch = timegm(&t)
        guard epoch > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(epoch - tzOffset))
    }

    @inline(never)
    private static func offlinePeer(node: TSAccess.Node, url: URL?, cached: CachedPeerWOL?, recent: [String: String]) -> DesktopPeer? {
        let lastSeen = parseRFC3339(node.LastSeen)
        if let cached {
            return DesktopPeer(id: node.ID, name: recent[node.ID] ?? cached.name, available: false,
                               deviceType: cached.deviceType, url: url, lan: cached.lan, lastSeen: lastSeen)
        }
        return recent[node.ID].map { DesktopPeer(id: node.ID, name: $0, available: false, url: url, lastSeen: lastSeen) }
    }

    /// Candidate desktop URLs in probe order: the private HTTPS Serve route when the tailnet
    /// issues certificates, then Direct Network on the node's tailnet IPv4 address.
    static func candidateURLs(for node: TSAccess.Node, httpsEnabled: Bool) -> [URL] {
        var urls: [URL] = []
        if httpsEnabled, let url = node.url { urls.append(url) }
        if let direct = node.directURL() { urls.append(direct) }
        return urls
    }

    private static func probe(
        url: URL, node: TSAccess.Node, cached: CachedPeerWOL?, measureWarm: Bool
    ) async -> DesktopPeer? {
        let request = URLRequest(url: url.appendingPathComponent("api/device"),
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 2)
        let started = CFAbsoluteTimeGetCurrent()
        guard let (data, response) = try? await directSession.data(for: request) else { return nil }
        let ms = max(1, Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded()))
        guard let peer = parseOnlinePeer(data: data, response: response, node: node, url: url, cached: cached, latencyMs: ms) else {
            return nil
        }
        // On background refreshes, measure one warm 1-RTT if the first probe paid cold connection cost.
        guard ms > 100, measureWarm else { return peer }
        let warmStart = CFAbsoluteTimeGetCurrent()
        guard let (_, warmResp) = try? await directSession.data(for: request),
              (warmResp as? HTTPURLResponse)?.statusCode == 200 else { return peer }
        let warmMs = max(1, Int(((CFAbsoluteTimeGetCurrent() - warmStart) * 1000).rounded()))
        return DesktopPeer(id: peer.id, name: peer.name, available: true,
                           latencyMs: warmMs, networkPath: peer.networkPath,
                           viewing: peer.viewing, deviceType: peer.deviceType,
                           url: peer.url, lan: peer.lan)
    }

    @inline(never)
    private static func finalizeDiscoveredPeers(
        probed: [DesktopPeer], latestNodes: [TSAccess.Node], wolCacheURL: URL
    ) -> [DesktopPeer] {
        var latestByID: [String: TSAccess.Node] = [:]
        for n in latestNodes { latestByID[n.ID] = n }
        let finalPeers = sortedPeers(probed.map { peer in
            guard peer.available, let node = latestByID[peer.id] else { return peer }
            return DesktopPeer(id: peer.id, name: peer.name, available: true,
                               latencyMs: peer.latencyMs, networkPath: node.activeNetworkPath ?? peer.networkPath,
                               viewing: peer.viewing, deviceType: peer.deviceType, url: peer.url ?? node.url,
                               lan: peer.lan)
        })
        WakeOnLAN.cacheOnlinePeers(finalPeers, to: wolCacheURL)
        return finalPeers
    }

    static func discover(
        recent: [String: String],
        tailnet prefetched: TSAccess.Tailnet? = nil,
        wolCacheURL: URL = SettingsStore.defaultURL,
        onPartial: (@Sendable ([DesktopPeer]) -> Void)? = nil
    ) async throws -> [DesktopPeer] {
        let tailnet = if let prefetched { prefetched } else { try await TSAccess.tailnet() }
        let nodes = tailnet.peers
        let desktopNodes = nodes.filter { ["macOS", "windows", "linux"].contains($0.OS) }
        let cachedWOL = WakeOnLAN.loadCachedPeers(from: wolCacheURL)
        let measureWarm = onPartial == nil
        let probed: [DesktopPeer] = await withTaskGroup(of: DesktopPeer?.self) { group in
            for node in desktopNodes {
                let cached = cachedWOL[node.ID]
                let urls = candidateURLs(for: node, httpsEnabled: tailnet.httpsEnabled)
                group.addTask {
                    if node.Online {
                        for url in urls {
                            if let peer = await probe(url: url, node: node, cached: cached, measureWarm: measureWarm) {
                                return peer
                            }
                        }
                    }
                    return offlinePeer(node: node, url: urls.first, cached: cached, recent: recent)
                }
            }
            var peers: [DesktopPeer] = []
            for await peer in group {
                if let peer {
                    peers.append(peer)
                    if peer.available, let onPartial {
                        onPartial(sortedPeers(peers))
                    }
                }
            }
            return peers
        }
        // Re-read Tailscale status once after probing so Active/CurAddr/Relay reflect the fresh traffic.
        let latestNodes: [TSAccess.Node]
        if probed.contains(where: \.available), let latest = try? await TSAccess.peers() {
            latestNodes = latest
        } else {
            latestNodes = nodes
        }
        return finalizeDiscoveredPeers(probed: probed, latestNodes: latestNodes, wolCacheURL: wolCacheURL)
    }
}
