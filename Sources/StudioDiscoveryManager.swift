// SPDX-License-Identifier: MPL-2.0
import Foundation
import Network

/// A local OrbitScan Studio host discovered via Bonjour / mDNS (`_orbitscan._tcp` or `_https._tcp`).
struct DiscoveredStudioServer: Identifiable, Equatable {
    let id: String
    let name: String
    let host: String
    let port: Int
    let serviceType: String
    let publicKeySHA256: String?
    let authRequired: Bool?
    let version: String?
    let localHostname: String?

    init(
        id: String,
        name: String,
        host: String,
        port: Int,
        serviceType: String,
        publicKeySHA256: String? = nil,
        authRequired: Bool? = nil,
        version: String? = nil,
        localHostname: String? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.serviceType = serviceType
        self.publicKeySHA256 = publicKeySHA256
        self.authRequired = authRequired
        self.version = version
        self.localHostname = localHostname
    }

    var urlString: String {
        let formattedHost = ConnectionValidation.formatHostForURL(host)
        return "https://\(formattedHost):\(port)"
    }
}

/// Browses local Wi-Fi via Apple's Network.framework (`NWBrowser`) for OrbitScan Studio Macs.
final class StudioDiscoveryManager: ObservableObject {
    @Published var servers: [DiscoveredStudioServer] = []
    @Published var isSearching = false
    @Published var statusNote = "Idle"

    private var browsers: [NWBrowser] = []
    private var activeProbes: [String: NWConnection] = [:]
    private let queue = DispatchQueue(label: "org.orbitscan.ios.bonjour", qos: .utility)

    deinit {
        stopBrowsing()
    }

    func startBrowsing() {
        stopBrowsing()

        DispatchQueue.main.async {
            self.servers = []
            self.isSearching = true
            self.statusNote = "Scanning local network…"
        }

        let serviceTypes = ["_orbitscan._tcp", "_https._tcp"]
        for serviceType in serviceTypes {
            let params = NWParameters()
            params.includePeerToPeer = false
            // Request TXT records so `_orbitscan._tcp` metadata (`host`, `pk`, `auth`, `ver`, `proto`) is populated.
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: serviceType, domain: "local.")
            let browser = NWBrowser(for: descriptor, using: params)

            browser.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.isSearching = true
                        if self.servers.isEmpty {
                            self.statusNote = "Listening for OrbitScan Studio…"
                        }
                    case .failed(let error):
                        self.statusNote = "Discovery error: \(error.localizedDescription)"
                    case .waiting:
                        self.statusNote = "Waiting for local network permission…"
                    default:
                        break
                    }
                }
            }

            browser.browseResultsChangedHandler = { [weak self] results, _ in
                self?.handleBrowseResults(results, serviceType: serviceType)
            }

            browser.start(queue: queue)
            browsers.append(browser)
        }
    }

    func stopBrowsing() {
        for browser in browsers {
            browser.cancel()
        }
        browsers.removeAll()
        for (_, conn) in activeProbes {
            conn.cancel()
        }
        activeProbes.removeAll()
        DispatchQueue.main.async {
            self.isSearching = false
        }
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>, serviceType: String) {
        for result in results {
            guard case let .service(name, type, _, _) = result.endpoint else { continue }

            // Accept every _orbitscan._tcp service; for generic _https._tcp, filter to OrbitScan hosts.
            if serviceType == "_https._tcp", !name.localizedCaseInsensitiveContains("orbitscan") {
                continue
            }

            let txtMeta: BonjourTXTMeta
            if case .bonjour(let txtRecord) = result.metadata {
                txtMeta = ConnectionValidation.parseBonjourTXTRecord(txtRecord.dictionary)
            } else {
                txtMeta = BonjourTXTMeta(host: nil, publicKeySHA256: nil, authRequired: nil, version: nil, proto: nil)
            }

            // Reject non-HTTPS advertisements if `proto` is explicitly provided.
            if let proto = txtMeta.proto, proto != "https" {
                continue
            }

            let key = "\(name)|\(type)"
            resolveEndpoint(
                result.endpoint,
                key: key,
                name: name,
                serviceType: type,
                txtMeta: txtMeta,
                preferIPv4: true
            )
        }
    }

    private func resolveEndpoint(
        _ endpoint: NWEndpoint,
        key: String,
        name: String,
        serviceType: String,
        txtMeta: BonjourTXTMeta,
        preferIPv4: Bool
    ) {
        activeProbes[key]?.cancel()

        let params = NWParameters.tcp
        params.includePeerToPeer = false
        if preferIPv4, let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        let conn = NWConnection(to: endpoint, using: params)
        activeProbes[key] = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self, self.activeProbes[key] === conn else { return }
            switch state {
            case .ready:
                if let remote = conn.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    let cleanHost = Self.cleanHostString(host)
                    let resolvedPort = Int(port.rawValue)
                    if let preferredHost = ConnectionValidation.choosePreferredDiscoveredHost(
                        resolvedHost: cleanHost,
                        txtHost: txtMeta.host
                    ) {
                        let server = DiscoveredStudioServer(
                            id: key,
                            name: name,
                            host: preferredHost,
                            port: resolvedPort > 0 ? resolvedPort : 8443,
                            serviceType: serviceType,
                            publicKeySHA256: txtMeta.publicKeySHA256,
                            authRequired: txtMeta.authRequired,
                            version: txtMeta.version,
                            localHostname: txtMeta.host
                        )
                        self.upsertServer(server)
                    }
                }
                conn.cancel()
                self.activeProbes.removeValue(forKey: key)

            case .failed:
                conn.cancel()
                self.activeProbes.removeValue(forKey: key)
                if preferIPv4 {
                    self.resolveEndpoint(
                        endpoint,
                        key: key,
                        name: name,
                        serviceType: serviceType,
                        txtMeta: txtMeta,
                        preferIPv4: false
                    )
                }

            case .cancelled:
                self.activeProbes.removeValue(forKey: key)

            default:
                break
            }
        }

        conn.start(queue: queue)

        // Ensure short-lived probe timeout so failed resolutions don't linger; fall back from IPv4-only to any IP.
        let timeout: TimeInterval = preferIPv4 ? 1.5 : 2.5
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self = self, let existing = self.activeProbes[key], existing === conn else { return }
            existing.cancel()
            self.activeProbes.removeValue(forKey: key)
            if preferIPv4 {
                self.resolveEndpoint(
                    endpoint,
                    key: key,
                    name: name,
                    serviceType: serviceType,
                    txtMeta: txtMeta,
                    preferIPv4: false
                )
            }
        }
    }

    private func upsertServer(_ server: DiscoveredStudioServer) {
        DispatchQueue.main.async {
            if let idx = self.servers.firstIndex(where: { $0.id == server.id }) {
                self.servers[idx] = server
            } else {
                self.servers.append(server)
                self.servers.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
            self.statusNote = "Found \(self.servers.count) local Studio server(s)"
        }
    }

    private static func cleanHostString(_ host: NWEndpoint.Host) -> String {
        let raw: String
        switch host {
        case .name(let hostname, _):
            raw = hostname
        case .ipv4(let addr):
            raw = addr.debugDescription
        case .ipv6(let addr):
            raw = addr.debugDescription
        @unknown default:
            raw = host.debugDescription
        }
        // Strip interface scope suffix like %en0 (bare fe80:: link-local results are then filtered out).
        if let pct = raw.firstIndex(of: "%") {
            return String(raw[..<pct])
        }
        return raw.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
}
