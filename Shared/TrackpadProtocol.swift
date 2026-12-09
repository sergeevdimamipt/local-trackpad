import Foundation
import Network
import Security

struct PairingCode: Equatable {
    static let serviceType = "_local-trackpad._tcp"
    static let wireByteCount = prefix.utf8.count + 36 + 1 + 44
    private static let prefix = "localtrackpad:v1:"

    let serviceName: String
    let secret: Data

    init() {
        serviceName = UUID().uuidString.lowercased()
        var generator = SystemRandomNumberGenerator()
        secret = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count == Self.wireByteCount, text.hasPrefix(Self.prefix) else { return nil }
        let parts = text.dropFirst(Self.prefix.count).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = UUID(uuidString: String(parts[0])),
              let key = Data(base64Encoded: String(parts[1])), key.count == 32 else { return nil }
        serviceName = id.uuidString.lowercased()
        secret = key
    }

    var text: String { Self.prefix + serviceName + ":" + secret.base64EncodedString() }

    var endpoint: NWEndpoint {
        .service(name: serviceName, type: Self.serviceType, domain: "local.", interface: nil)
    }
}

enum TrackpadKey: UInt8 {
    case backspace = 1
    case enter = 2
    case spaceLeft = 3
    case spaceRight = 4
    case missionControl = 5
    case appExpose = 6
}

enum PointerCommand: Equatable {
    case move(x: Int16, y: Int16)
    case scroll(x: Int16, y: Int16)
    case leftClick
    case rightClick
    case text(String)
    case key(TrackpadKey)

    static let maximumDelta = 512
    static let maximumTextBytes = 1024
    static let byteCount = 5

    var bytes: Data { TrackpadMessage.input(self).encoded() ?? Data() }

    init?(_ bytes: Data) {
        guard case let .input(command)? = TrackpadMessage(bytes) else { return nil }
        self = command
    }

    static func canSendText(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= maximumTextBytes else { return false }
        return !text.unicodeScalars.contains {
            switch $0.value {
            case 0...31, 127...159, 0x2028...0x2029, 0xF700...0xF747: return true
            default: return false
            }
        }
    }
}

enum TrackpadMessage: Equatable {
    case input(PointerCommand)
    case remember(PairingCode)

    private enum Opcode: UInt8 {
        case move = 1
        case scroll = 2
        case leftClick = 3
        case rightClick = 4
        case key = 5
        case text = 6
        case remember = 7
    }

    init?(_ bytes: Data, extended: Bool = true) {
        guard let header = Self.header(bytes.prefix(PointerCommand.byteCount), extended: extended),
              bytes.count == PointerCommand.byteCount + header.payloadLength else { return nil }
        self.init(header, payload: bytes.dropFirst(PointerCommand.byteCount))
    }

    func encoded() -> Data? {
        switch self {
        case let .input(.move(x, y)):
            return Self.encodeMotion(.move, x, y)
        case let .input(.scroll(x, y)):
            return Self.encodeMotion(.scroll, x, y)
        case .input(.leftClick):
            return Self.encode(.leftClick)
        case .input(.rightClick):
            return Self.encode(.rightClick)
        case let .input(.key(key)):
            return Data([Opcode.key.rawValue, key.rawValue, 0, 0, 0])
        case let .input(.text(text)):
            guard PointerCommand.canSendText(text) else { return nil }
            return Self.encodePayload(.text, Data(text.utf8))
        case let .remember(code):
            return Self.encodePayload(.remember, Data(code.text.utf8))
        }
    }

    fileprivate static func receive(on connection: NWConnection, extended: Bool,
                                    completion: @escaping (TrackpadMessage?) -> Void) {
        TrackpadTransport.receive(exactly: PointerCommand.byteCount, on: connection) { bytes in
            guard let bytes, let header = Self.header(bytes, extended: extended) else {
                completion(nil)
                return
            }
            guard header.payloadLength > 0 else {
                completion(Self(header, payload: Data()))
                return
            }
            TrackpadTransport.receive(exactly: header.payloadLength, on: connection) { payload in
                completion(payload.flatMap { Self(header, payload: $0) })
            }
        }
    }

    private struct Header {
        let opcode: Opcode
        let first: UInt16
        let second: UInt16
        let payloadLength: Int
    }

    private static func header(_ bytes: Data, extended: Bool) -> Header? {
        guard bytes.count == PointerCommand.byteCount else { return nil }
        let values = Array(bytes)
        guard let opcode = Opcode(rawValue: values[0]), extended || opcode.rawValue < Opcode.key.rawValue else {
            return nil
        }
        let first = UInt16(values[1]) << 8 | UInt16(values[2])
        let second = UInt16(values[3]) << 8 | UInt16(values[4])
        let payloadLength: Int
        switch opcode {
        case .move, .scroll:
            guard abs(Int(Int16(bitPattern: first))) <= PointerCommand.maximumDelta,
                  abs(Int(Int16(bitPattern: second))) <= PointerCommand.maximumDelta else { return nil }
            payloadLength = 0
        case .leftClick, .rightClick:
            guard first == 0, second == 0 else { return nil }
            payloadLength = 0
        case .key:
            guard values[2] == 0, second == 0, TrackpadKey(rawValue: values[1]) != nil else { return nil }
            payloadLength = 0
        case .text:
            guard second == 0, (1...PointerCommand.maximumTextBytes).contains(Int(first)) else { return nil }
            payloadLength = Int(first)
        case .remember:
            guard second == 0, Int(first) == PairingCode.wireByteCount else { return nil }
            payloadLength = Int(first)
        }
        return Header(opcode: opcode, first: first, second: second, payloadLength: payloadLength)
    }

    private init?(_ header: Header, payload: Data) {
        switch header.opcode {
        case .move:
            self = .input(.move(x: Int16(bitPattern: header.first), y: Int16(bitPattern: header.second)))
        case .scroll:
            self = .input(.scroll(x: Int16(bitPattern: header.first), y: Int16(bitPattern: header.second)))
        case .leftClick:
            self = .input(.leftClick)
        case .rightClick:
            self = .input(.rightClick)
        case .key:
            guard let key = TrackpadKey(rawValue: UInt8(header.first >> 8)) else { return nil }
            self = .input(.key(key))
        case .text:
            guard let text = String(data: payload, encoding: .utf8), PointerCommand.canSendText(text) else { return nil }
            self = .input(.text(text))
        case .remember:
            guard let text = String(data: payload, encoding: .ascii), let code = PairingCode(text),
                  code.text == text else { return nil }
            self = .remember(code)
        }
    }

    private static func encodeMotion(_ opcode: Opcode, _ x: Int16, _ y: Int16) -> Data? {
        guard abs(Int(x)) <= PointerCommand.maximumDelta, abs(Int(y)) <= PointerCommand.maximumDelta else {
            return nil
        }
        return encode(opcode, UInt16(bitPattern: x), UInt16(bitPattern: y))
    }

    private static func encodePayload(_ opcode: Opcode, _ payload: Data) -> Data {
        var bytes = encode(opcode, UInt16(payload.count))
        bytes.append(payload)
        return bytes
    }

    private static func encode(_ opcode: Opcode, _ first: UInt16 = 0, _ second: UInt16 = 0) -> Data {
        Data([opcode.rawValue, UInt8(first >> 8), UInt8(truncatingIfNeeded: first),
              UInt8(second >> 8), UInt8(truncatingIfNeeded: second)])
    }
}

enum RememberResponse: UInt8 {
    case saved = 1
    case alreadyPaired = 2
    case storageError = 3

    init?(_ bytes: Data) {
        guard bytes.count == 1, let byte = bytes.first else { return nil }
        self.init(rawValue: byte)
    }

    var bytes: Data { Data([rawValue]) }
}

enum TrackpadTransport {
    static let accepted = Data([0])
    private static let applicationProtocol = "local-trackpad-input-v2"
    private static let cipherSuite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!

    static func parameters(for code: PairingCode, extended: Bool = true) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(security, cipherSuite)
        // Подлинность проверяет общий ключ из QR-кода или из сохранённой пары.
        sec_protocol_options_set_peer_authentication_required(security, false)
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        let key = code.secret.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(code.serviceName.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(security, key as __DispatchData, identity as __DispatchData)
        if extended {
            applicationProtocol.withCString { sec_protocol_options_add_tls_application_protocol(security, $0) }
        }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 3
        return NWParameters(tls: tls, tcp: tcp)
    }

    static func usesPairingKey(_ connection: NWConnection) -> Bool {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return false
        }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata) == cipherSuite
    }

    static func supportsExtendedInput(_ connection: NWConnection) -> Bool {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return false
        }
        let metadata = tls.securityProtocolMetadata
        if #available(macOS 15.5, iOS 18.5, *) {
            guard let negotiated = sec_protocol_metadata_copy_negotiated_protocol(metadata) else { return false }
            defer { free(UnsafeMutableRawPointer(mutating: negotiated)) }
            return String(cString: negotiated) == applicationProtocol
        } else {
            guard let negotiated = sec_protocol_metadata_get_negotiated_protocol(metadata) else { return false }
            return String(cString: negotiated) == applicationProtocol
        }
    }

    static func send(_ bytes: Data, on connection: NWConnection, completion: @escaping (NWError?) -> Void) {
        connection.send(content: bytes, completion: .contentProcessed(completion))
    }

    static func receive(exactly count: Int, on connection: NWConnection, completion: @escaping (Data?) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
            completion(error == nil && data?.count == count ? data : nil)
        }
    }

    static func receiveMessage(on connection: NWConnection, extended: Bool,
                               completion: @escaping (TrackpadMessage?) -> Void) {
        TrackpadMessage.receive(on: connection, extended: extended, completion: completion)
    }
}
