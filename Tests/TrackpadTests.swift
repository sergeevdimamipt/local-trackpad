import Combine
import Foundation
import Network
import Vision
import XCTest

final class TrackpadTests: XCTestCase {
    func testPairingCodeRoundTripThroughQR() throws {
        let original = PairingCode()
        let decoded = try decodeImage(for: original)
        XCTAssertTrue(PairingCode(decoded) == original)
        XCTAssertNotNil(PairingCode("\n" + decoded + "\n"))
        XCTAssertNil(PairingCode("https://example.com"))
        XCTAssertNil(PairingCode(String(decoded.dropLast())))
        XCTAssertNil(PairingCode(decoded.replacingOccurrences(of: "v1", with: "v2")))
    }

    func testPointerCommandsAndInvalidFrames() {
        let commands: [PointerCommand] = [
            .move(x: -512, y: 17), .scroll(x: -1, y: 512), .leftClick, .rightClick,
        ]
        for command in commands {
            XCTAssertEqual(PointerCommand(command.bytes), command)
        }
        XCTAssertEqual(PointerCommand(Data([1, 255, 254, 0, 3])), .move(x: -2, y: 3))
        XCTAssertNil(PointerCommand(Data([1, 0, 0])))
        XCTAssertNil(PointerCommand(Data([5, 0, 0, 0, 0])))
        XCTAssertNil(PointerCommand(Data([3, 0, 1, 0, 0])))
        XCTAssertNil(PointerCommand(.init([1, 128, 0, 0, 0])))
    }

    @MainActor
    func testBonjourConnectionFromDecodedQRRejectsWrongKeyAndDeliversCommands() async throws {
        let commands: [PointerCommand] = [
            .move(x: 12, y: -7), .leftClick, .rightClick, .scroll(x: -20, y: 31),
        ]
        let delivered = expectation(description: "Команды получены в исходном порядке")
        delivered.expectedFulfillmentCount = commands.count
        var received: [PointerCommand] = []
        let host = TrackpadHost(store: MemoryPeerStore()) { command in
            received.append(command)
            delivered.fulfill()
        }
        let client = TrackpadClient(store: MemoryPeerStore())
        let wrongClient = TrackpadClient(store: MemoryPeerStore())
        defer {
            client.disconnect()
            wrongClient.disconnect()
            host.stop()
        }

        let code = try await startPairing(host)
        let scannedText = try decodeImage(for: code)

        let rejected = expectation(description: "Неверный ключ отклонён")
        let rejectionObservation = wrongClient.$status.sink {
            if case .failed = $0 { rejected.fulfill() }
        }
        let wrongText = scannedText.replacingOccurrences(
            of: code.secret.base64EncodedString(), with: PairingCode().secret.base64EncodedString()
        )
        let retried = expectation(description: "После неверного ключа доступен тот же QR")
        var listenerRestarted = false
        let hostObservation = host.$status.first { state in
            if state == .starting { listenerRestarted = true }
            return listenerRestarted && state == .pairing(code)
        }.sink { _ in retried.fulfill() }
        wrongClient.connect(wrongText)
        await fulfillment(of: [rejected, retried], timeout: 14)
        rejectionObservation.cancel()
        hostObservation.cancel()
        XCTAssertTrue(received.isEmpty)

        let connected = expectation(description: "Клиент подключился после чтения QR")
        let connectionObservation = client.$status.sink {
            if $0 == .connected { connected.fulfill() }
        }
        client.connect(scannedText)
        await fulfillment(of: [connected], timeout: 14)
        connectionObservation.cancel()
        guard host.status == .connected else { return XCTFail("Mac не подтвердил подключение") }
        commands.forEach(client.send)
        await fulfillment(of: [delivered], timeout: 4)
        XCTAssertEqual(received, commands)

        let disconnected = expectation(description: "Клиент обнаружил отключение")
        let disconnectionObservation = client.$status.sink {
            if case .failed = $0 { disconnected.fulfill() }
        }
        host.stop()
        await fulfillment(of: [disconnected], timeout: 4)
        disconnectionObservation.cancel()
        XCTAssertEqual(host.status, .stopped)
    }

    func testInputMessagesValidateTextLengthsAndKeys() throws {
        let phrase = "Привет, switch! 👩🏽‍💻 e\u{0301}"
        let message = TrackpadMessage.input(.text(phrase))
        let encoded = try XCTUnwrap(message.encoded())
        XCTAssertEqual(TrackpadMessage(encoded), message)
        XCTAssertNil(TrackpadMessage(encoded, extended: false))
        XCTAssertNil(TrackpadMessage(encoded.dropLast()))
        XCTAssertNil(TrackpadMessage(Data([6, 4, 1, 0, 0])))
        XCTAssertNil(TrackpadMessage(Data([6, 0, 1, 0, 0, 255])))
        for invalid in ["", "a\n", "a\u{0}", "\u{F700}", String(repeating: "я", count: 513)] {
            XCTAssertNil(TrackpadMessage.input(.text(invalid)).encoded())
        }

        for key in [TrackpadKey.enter, .backspace, .missionControl, .spaceRight] {
            let frame = TrackpadMessage.input(.key(key))
            let bytes = try XCTUnwrap(frame.encoded())
            XCTAssertEqual(TrackpadMessage(bytes), frame)
            XCTAssertNil(TrackpadMessage(bytes, extended: false))
        }
        XCTAssertNil(TrackpadMessage(Data([5, 255, 0, 0, 0])))
        XCTAssertNil(TrackpadMessage(Data([5, TrackpadKey.enter.rawValue, 0, 0, 1])))

        let pairing = TrackpadMessage.remember(PairingCode())
        let secretFrame = try XCTUnwrap(pairing.encoded())
        XCTAssertTrue(TrackpadMessage(secretFrame) == pairing)
        XCTAssertNil(TrackpadMessage(secretFrame, extended: false))
        XCTAssertNil(TrackpadMessage(secretFrame.dropLast()))
    }

    func testTapAndGesturesDoNotEmitAccidentalClicks() {
        var interpreter = TrackpadTouchInterpreter()
        func update(_ count: Int, _ x: CGFloat, _ y: CGFloat, _ time: TimeInterval,
                    extended: Bool = true) -> PointerCommand? {
            interpreter.update(count: count, location: CGPoint(x: x, y: y), timestamp: time,
                               supportsExtendedInput: extended)
        }

        XCTAssertNil(update(1, 0, 0, 0))
        XCTAssertEqual(update(0, 2, 1, 0.1), .leftClick)
        XCTAssertNil(update(0, 2, 1, 0.11))

        XCTAssertNil(update(1, 0, 0, 1))
        XCTAssertEqual(update(1, 12, 0, 1.1), .move(x: 12, y: 0))
        XCTAssertNil(update(0, 12, 0, 1.2))

        XCTAssertNil(update(1, 0, 0, 2))
        XCTAssertNil(update(2, 30, 30, 2.01))
        XCTAssertEqual(update(2, 31, 32, 2.05), .scroll(x: 1, y: 2))
        XCTAssertNil(update(1, 0, 0, 2.07))
        XCTAssertNil(update(0, 0, 0, 2.1))

        XCTAssertNil(update(1, 0, 0, 3))
        interpreter.cancel()
        XCTAssertNil(update(0, 0, 0, 3.1))

        for fingers in [3, 4] {
            XCTAssertNil(update(fingers, 40, 100, 4))
            XCTAssertEqual(update(fingers, 41, 52, 4.1), .key(.missionControl))
            XCTAssertNil(update(fingers, 42, 0, 4.2))
            XCTAssertNil(update(0, 42, 0, 4.3))
        }
        XCTAssertNil(update(3, 100, 20, 5))
        XCTAssertNil(update(4, 200, 30, 5.01))
        XCTAssertEqual(update(4, 153, 31, 5.02), .key(.spaceLeft))
        XCTAssertNil(update(0, 153, 31, 5.1))
        XCTAssertNil(update(4, 100, 20, 6, extended: false))
        XCTAssertNil(update(4, 100, 90, 6.1, extended: false))
    }

    func testKeychainStoresOneLocalCredentialAndRemovesIt() throws {
        let account = "test-\(UUID().uuidString)"
        let store = KeychainPeerStore(account: account)
        defer { try? store.remove() }
        XCTAssertNil(try store.load())
        let first = PairingCode()
        try store.save(first)
        XCTAssertTrue(try KeychainPeerStore(account: account).load() == first)
        let second = PairingCode()
        try store.save(second)
        XCTAssertTrue(try store.load() == second)
        try store.remove()
        try store.remove()
        XCTAssertNil(try store.load())
    }

    @MainActor
    func testRememberedPairReconnectsAfterRestartAndForgetRevokesIt() async throws {
        let macStore = MemoryPeerStore()
        let phoneStore = MemoryPeerStore()
        let host = TrackpadHost(store: macStore) { _ in }
        let client = TrackpadClient(store: phoneStore)
        let qr = try await startPairing(host)
        client.connect(qr.text, remember: true)
        await waitFor(client.$status) { $0 == .connected }
        XCTAssertTrue(client.supportsExtendedInput)
        XCTAssertTrue(host.hasRememberedPhone)
        XCTAssertTrue(client.hasRememberedMac)
        let saved = try XCTUnwrap(macStore.load())
        XCTAssertTrue(saved == phoneStore.load())
        XCTAssertFalse(saved == qr)
        host.stop()
        client.disconnect()

        let delivered = expectation(description: "Текст, клавиша и клик после повторного подключения")
        delivered.expectedFulfillmentCount = 3
        var commands: [PointerCommand] = []
        let reopenedHost = TrackpadHost(store: macStore) { command in
            commands.append(command)
            delivered.fulfill()
        }
        let reopenedClient = TrackpadClient(store: phoneStore)
        defer {
            reopenedClient.disconnect()
            reopenedHost.stop()
        }

        reopenedHost.resumeRemembered()
        await waitFor(reopenedHost.$status) { $0 == .readyForRemembered }
        reopenedClient.connectRemembered()
        await waitFor(reopenedClient.$status) { $0 == .connected }
        let expected: [PointerCommand] = [.text("Я 👩🏽‍💻"), .key(.enter), .leftClick]
        expected.forEach(reopenedClient.send)
        await fulfillment(of: [delivered], timeout: 4)
        XCTAssertEqual(commands, expected)

        reopenedHost.forgetPhone()
        reopenedClient.send(.rightClick)
        await waitFor(reopenedClient.$status) { if case .failed = $0 { return true }; return false }
        XCTAssertFalse(reopenedHost.hasRememberedPhone)
        XCTAssertNil(macStore.load())
        XCTAssertTrue(phoneStore.load() == saved)
        XCTAssertEqual(commands, expected)
        reopenedHost.resumeRemembered()
        XCTAssertEqual(reopenedHost.status, .stopped)

        let newQR = try await startPairing(reopenedHost)
        XCTAssertNotEqual(newQR.serviceName, saved.serviceName)
        XCTAssertFalse(newQR.secret == saved.secret)
        let revokedKeyOnNewService = newQR.text.replacingOccurrences(
            of: newQR.secret.base64EncodedString(), with: saved.secret.base64EncodedString()
        )
        reopenedClient.connect(revokedKeyOnNewService)
        await waitFor(reopenedClient.$status, timeout: 14) { if case .failed = $0 { return true }; return false }
        await waitFor(reopenedHost.$status) { $0 == .pairing(newQR) }
        XCTAssertEqual(commands, expected)

        reopenedClient.connect(newQR.text, remember: true)
        await waitFor(reopenedClient.$status) { $0 == .connected }
        let replacement = try XCTUnwrap(macStore.load())
        XCTAssertFalse(replacement == saved)
        XCTAssertTrue(replacement == phoneStore.load())
    }

    @MainActor
    func testFailedMacSaveDoesNotClaimPairing() async throws {
        let macStore = MemoryPeerStore()
        macStore.failSaving = true
        let phoneStore = MemoryPeerStore()
        let host = TrackpadHost(store: macStore) { _ in XCTFail("Команд не должно быть") }
        let client = TrackpadClient(store: phoneStore)
        defer { client.disconnect(); host.stop() }
        let code = try await startPairing(host)
        client.connect(code.text, remember: true)
        await waitFor(client.$status) { if case .failed = $0 { return true }; return false }
        XCTAssertFalse(host.hasRememberedPhone)
        XCTAssertFalse(client.hasRememberedMac)
        XCTAssertNil(macStore.load())
        XCTAssertNil(phoneStore.load())
    }

    @MainActor
    func testForgetFailureStopsWaitingWithoutLosingRetry() async throws {
        let store = MemoryPeerStore()
        try store.save(PairingCode())
        let host = TrackpadHost(store: store) { _ in XCTFail("Команд не должно быть") }
        host.resumeRemembered()
        await waitFor(host.$status) { $0 == .readyForRemembered }
        store.failRemoval = true
        host.forgetPhone()
        guard case .failed = host.status else { return XCTFail("Не показана ошибка удаления") }
        host.resumeRemembered()
        guard case .failed = host.status else { return XCTFail("Старое подключение возобновилось") }
        XCTAssertTrue(host.hasRememberedPhone)
        XCTAssertNotNil(store.load())
        store.failRemoval = false
        host.forgetPhone()
        XCTAssertFalse(host.hasRememberedPhone)
        XCTAssertNil(store.load())
    }

    @MainActor
    func testPreviousClientCanStillUseOneTimeQR() async throws {
        let delivered = expectation(description: "Разовый клик через старый протокол")
        let host = TrackpadHost(store: MemoryPeerStore()) { command in
            XCTAssertEqual(command, .leftClick)
            delivered.fulfill()
        }
        let code = try await startPairing(host)
        let legacy = NWConnection(to: code.endpoint, using: TrackpadTransport.parameters(for: code, extended: false))
        defer {
            host.stop()
            legacy.cancel()
        }
        legacy.stateUpdateHandler = { [weak legacy] state in
            guard let legacy, state == .ready else { return }
            XCTAssertTrue(TrackpadTransport.usesPairingKey(legacy))
            XCTAssertFalse(TrackpadTransport.supportsExtendedInput(legacy))
            TrackpadTransport.receive(exactly: 1, on: legacy) { ack in
                XCTAssertEqual(ack, TrackpadTransport.accepted)
                TrackpadTransport.send(PointerCommand.leftClick.bytes, on: legacy) { error in
                    XCTAssertNil(error)
                }
            }
        }
        legacy.start(queue: .main)
        await fulfillment(of: [delivered], timeout: 14)
    }

    @MainActor
    private func waitFor<T>(_ publisher: Published<T>.Publisher, timeout: TimeInterval = 10,
                            matching predicate: @escaping (T) -> Bool) async {
        let ready = expectation(description: "Ожидаемое состояние соединения")
        let observation = publisher.first(where: predicate).sink { _ in ready.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [ready], timeout: timeout)
    }

    @MainActor
    private func startPairing(_ host: TrackpadHost) async throws -> PairingCode {
        let published = expectation(description: "Bonjour опубликовал сервис")
        var pairingCode: PairingCode?
        let observation = host.$status.sink {
            if case .pairing(let code) = $0 {
                pairingCode = code
                published.fulfill()
            }
        }
        defer { observation.cancel() }
        host.start()
        await fulfillment(of: [published], timeout: 12)
        return try XCTUnwrap(pairingCode)
    }

    private func decodeImage(for code: PairingCode) throws -> String {
        let image = try XCTUnwrap(PairingImage.render(code))
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return try XCTUnwrap(request.results?.first?.payloadStringValue)
    }
}


private final class MemoryPeerStore: RememberedPeerStore {
    private enum FixtureError: Error { case removalFailed, saveFailed }

    private var code: PairingCode?
    var failRemoval = false
    var failSaving = false

    func load() -> PairingCode? { code }

    func save(_ code: PairingCode) throws {
        if failSaving { throw FixtureError.saveFailed }
        self.code = code
    }

    func remove() throws {
        if failRemoval { throw FixtureError.removalFailed }
        code = nil
    }
}
