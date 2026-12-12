import Darwin
import Foundation
import IOKit
import SystemConfiguration

public struct RedmineLANSettings: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Hashable, Sendable { case automatic, manual }

    public var enabled = false
    public var mode: Mode = .automatic
    public var interface: String?
    public internal(set) var automaticPort: UInt16?
    public var manual: RedmineLAN?

    public init() {}

    var reservedPorts: Set<UInt16> { Set([automaticPort, manual?.port].compactMap { $0 }) }

    var savedManual: RedmineLAN? { enabled && mode == .manual ? manual : nil }

    func validate(ports: RedminePorts) throws {
        try manual?.validate()
        try validateRedminePorts(ports.all + reservedPorts.sorted())
        if enabled, mode == .manual, manual == nil {
            throw LocalWebError(StoredMessage("redmine.lan-input"))
        }
    }
}

public enum RedmineLANPasswordIssue: String, Codable, Sendable {
    case initialPassword, queryFailed

    var message: StoredMessage {
        StoredMessage(self == .initialPassword ? "redmine.initial-password-change-required" : "redmine.password-check-failed")
    }

    public var reason: String { message.display }
}

public struct RedmineLANConfiguration: Codable, Equatable, Sendable {
    public let settings: RedmineLANSettings
    public let interface: String?
    public let interfaceLabel: String?
    public let binding: RedmineLAN?
    public internal(set) var passwordIssue: RedmineLANPasswordIssue? = nil

    public var url: URL? { binding?.url }

    func validatedForWebStart(ownsSchema: () -> Bool, imported: () -> Bool,
                              passwordIssue: () -> RedmineLANPasswordIssue?) throws -> Self {
        guard ownsSchema() else { throw CreationMismatch() }
        guard binding != nil, !imported(), let issue = passwordIssue() else { return self }
        guard ownsSchema() else { throw CreationMismatch() }
        return Self(settings: settings, interface: nil, interfaceLabel: nil, binding: nil, passwordIssue: issue)
    }
}

public struct RedmineLANCandidate: Codable, Equatable, Sendable {
    public let interface: String
    public let label: String
    public let address: String
    public let cidr: String?
    public let reason: String?
}

public struct RedmineLANPreview: Sendable {
    public let configuration: RedmineLANConfiguration?
    public let reason: String?
}

public struct RedmineLANNetwork: Codable, Sendable {
    struct Interface {
        let name: String
        let kind: String
        let flags: UInt32
        let address: UInt32
        let mask: UInt32?
        var isPhysical = true
    }

    public let candidates: [RedmineLANCandidate]
    public let primaryInterface: String?

    init(interfaces: [Interface], primaryInterface: String?) {
        self.primaryInterface = primaryInterface
        candidates = interfaces.compactMap { item -> RedmineLANCandidate? in
            let wifi = item.kind == kSCNetworkInterfaceTypeIEEE80211 as String
            guard wifi || item.kind == kSCNetworkInterfaceTypeEthernet as String,
                  item.isPhysical, matches(item.name, #"^en[0-9]+\z"#),
                  item.flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  item.flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  item.address != 0, item.address >> 16 != 0xA9FE else { return nil }
            let address = Self.ipv4(item.address)
            let label = "\(coreText(wifi ? "redmine.lan-wifi" : "redmine.lan-ethernet")) (\(item.name))"
            let prefix = item.mask.map { (~$0).leadingZeroBitCount } ?? 0
            guard let mask = item.mask, mask.nonzeroBitCount == prefix else {
                return RedmineLANCandidate(interface: item.name, label: label, address: address, cidr: nil,
                                           reason: coreText("redmine.lan-mask-invalid"))
            }
            let cidr = "\(Self.ipv4(item.address & mask))/\(prefix)"
            let reason = (16...30).contains(prefix) ? nil : coreText("redmine.lan-mask-range", "/\(prefix)")
            return RedmineLANCandidate(interface: item.name, label: label, address: address, cidr: cidr, reason: reason)
        }
    }

    private static func ipv4(_ value: UInt32) -> String {
        [24, 16, 8, 0].map { String((value >> $0) & 255) }.joined(separator: ".")
    }

    public func select(_ interface: String?) throws -> RedmineLANCandidate {
        // getifaddrs lists the primary IPv4 before aliases on the same interface.
        var seen: Set<String> = []
        let usable = candidates.filter { $0.reason == nil && seen.insert($0.interface).inserted }
        if let interface {
            let matching = usable.filter { $0.interface == interface }
            if matching.count == 1 { return matching[0] }
            if matching.isEmpty {
                let details = candidates.filter { $0.interface == interface }.map {
                    "\($0.address) (\($0.reason ?? ""))"
                }.joined(separator: ", ")
                throw LocalWebError(StoredMessage("redmine.lan-interface-unavailable", interface, details))
            }
        } else {
            if usable.count == 1 { return usable[0] }
            let primary = usable.filter { $0.interface == primaryInterface }
            if primary.count == 1 { return primary[0] }
            if usable.isEmpty {
                let details = candidates.map { "\($0.label) \($0.address) (\($0.reason ?? ""))" }.joined(separator: ", ")
                throw LocalWebError(StoredMessage("redmine.lan-no-candidates", details))
            }
        }
        let details = usable.map { "\($0.label) \($0.address)" }.joined(separator: ", ")
        throw LocalWebError(StoredMessage("redmine.lan-ambiguous", details))
    }

    public var selectionIssue: String? { selectionIssue(for: nil) }

    public func selectionIssue(for interface: String?) -> String? {
        do { _ = try select(interface); return nil }
        catch { return error.localizedDescription }
    }

    func resolve(_ settings: RedmineLANSettings) throws -> RedmineLANConfiguration {
        if !settings.enabled || settings.mode == .manual {
            if settings.enabled && settings.manual == nil {
                throw LocalWebError(StoredMessage("redmine.lan-input"))
            }
            return RedmineLANConfiguration(settings: settings, interface: nil, interfaceLabel: nil, binding: settings.savedManual)
        }
        let candidate = try select(settings.interface)
        guard let cidr = candidate.cidr, let port = settings.automaticPort else {
            throw LocalWebError(StoredMessage("redmine.lan-port-unsaved"))
        }
        return RedmineLANConfiguration(settings: settings, interface: candidate.interface, interfaceLabel: candidate.label,
                                       binding: try RedmineLAN(address: candidate.address, port: port, allowed: [cidr]))
    }

    public func preview(_ settings: RedmineLANSettings) -> RedmineLANPreview {
        do { return RedmineLANPreview(configuration: try resolve(settings), reason: nil) }
        catch { return RedmineLANPreview(configuration: nil, reason: error.localizedDescription) }
    }

    public static func current() throws -> RedmineLANNetwork {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else {
            throw LocalWebError(StoredMessage("redmine.lan-network-unavailable", String(cString: strerror(errno))))
        }
        defer { freeifaddrs(first) }
        var kinds: [String: String] = [:]
        for interface in (SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? [] {
            guard let bsd = SCNetworkInterfaceGetBSDName(interface),
                  let type = SCNetworkInterfaceGetInterfaceType(interface) else { continue }
            let name = bsd as String
            let kind = type as String
            if kind == kSCNetworkInterfaceTypeIEEE80211 as String ||
                (kind == kSCNetworkInterfaceTypeEthernet as String && physicalEthernet(name)) {
                kinds[name] = kind
            }
        }
        let store = SCDynamicStoreCreate(nil, "LocalRedmineServer" as CFString, nil, nil)
        let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        func ipv4Address(_ pointer: UnsafePointer<sockaddr>?) -> UInt32? {
            guard let pointer, pointer.pointee.sa_family == AF_INET else { return nil }
            return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
        }
        var interfaces: [Interface] = []
        var next = first
        while let entry = next {
            let item = entry.pointee
            next = item.ifa_next
            let name = String(cString: item.ifa_name)
            if let kind = kinds[name], let address = ipv4Address(item.ifa_addr) {
                interfaces.append(Interface(name: name, kind: kind, flags: item.ifa_flags,
                                            address: address, mask: ipv4Address(item.ifa_netmask)))
            }
        }
        return RedmineLANNetwork(interfaces: interfaces, primaryInterface: global?["PrimaryInterface"] as? String)
    }

    private static func physicalEthernet(_ name: String) -> Bool {
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
        while entry != IO_OBJECT_NULL {
            let isHardware = ["IOPCIDevice", "IOUSBHostDevice", "AppleARMIODevice"].contains(where: { name in
                name.withCString { IOObjectConformsTo(entry, $0) != 0 }
            })
            var parent: io_registry_entry_t = IO_OBJECT_NULL
            let hasParent = !isHardware && IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS
            IOObjectRelease(entry)
            if isHardware { return true }
            guard hasParent else { break }
            entry = parent
        }
        return false
    }
}

// The provider is injectable so resolution can be tested without using the Mac's network.
func resolveRedmineLAN(_ settings: RedmineLANSettings,
                       network: () throws -> RedmineLANNetwork = RedmineLANNetwork.current) throws -> RedmineLANConfiguration {
    guard settings.enabled && settings.mode == .automatic else {
        return try RedmineLANNetwork(interfaces: [], primaryInterface: nil).resolve(settings)
    }
    do { return try network().resolve(settings) }
    catch {
        guard let port = settings.automaticPort else { throw error }
        throw LocalWebError(.localized("redmine.lan-resolution-failure", [.text(String(port)), StoredMessage(error)]))
    }
}
