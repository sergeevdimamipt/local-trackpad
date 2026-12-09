import Combine
import Foundation
import Network

final class TrackpadClient: ObservableObject {
    enum Status: Equatable {
        case idle, connecting, connected, failed(String)
    }

    @Published private(set) var status = Status.idle
    @Published private(set) var hasRememberedMac = false
    @Published private(set) var supportsExtendedInput = false
    private var connection: NWConnection?
    private var timeout: DispatchWorkItem?
    private var pending: [Data] = []
    private var sending = false
    private let store: RememberedPeerStore

    init(store: RememberedPeerStore = KeychainPeerStore(account: "mac")) {
        self.store = store
        do {
            hasRememberedMac = try store.load() != nil
        } catch {
            status = .failed("Не удалось прочитать пару в Связке ключей. Можно подключиться по QR-коду.")
        }
    }

    func connect(_ text: String, remember: Bool = false) {
        guard let code = PairingCode(text) else {
            fail("Это не QR-код тачпада. Отсканируйте код в приложении на Mac.")
            return
        }
        connect(code, isRemembered: false, remember: remember)
    }

    func connectRemembered() {
        do {
            guard let code = try store.load() else {
                hasRememberedMac = false
                fail("Сканируйте QR-код на Mac, чтобы создать пару.")
                return
            }
            connect(code, isRemembered: true, remember: false)
        } catch {
            fail("Не удалось прочитать сохранённую пару в Связке ключей.")
        }
    }

    private func connect(_ code: PairingCode, isRemembered: Bool, remember: Bool) {
        disconnect()
        let connection = NWConnection(to: code.endpoint, using: TrackpadTransport.parameters(for: code))
        self.connection = connection
        status = .connecting
        let connectError = isRemembered
            ? "Не удалось подключиться. Откройте приложение на Mac. Если пара удалена, отсканируйте новый QR-код."
            : "Mac не ответил. Проверьте общую сеть Wi-Fi и откройте новый QR-код."
        let timeout = DispatchWorkItem { [weak self] in self?.fail(connectError) }
        self.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timeout)

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection else { return }
            switch state {
            case .ready:
                guard TrackpadTransport.usesPairingKey(connection) else {
                    self.fail("Не удалось проверить ключ. Откройте новый QR-код на Mac.")
                    return
                }
                let extended = TrackpadTransport.supportsExtendedInput(connection)
                guard !isRemembered || extended else {
                    self.fail("Обновите приложение на Mac для подключения сохранённой пары.")
                    return
                }
                self.waitForMac(connection, extended: extended, remember: remember)
            case .waiting(let error):
                if case .dns(let code) = error, code == -65570 {
                    self.fail("Разрешите доступ к локальной сети в настройках iPhone.")
                }
            case .failed, .cancelled:
                self.fail(connectError)
            default: break
            }
        }
        connection.pathUpdateHandler = { [weak self, weak connection] path in
            guard let self, let connection, self.connection === connection, self.status == .connected else { return }
            if path.status == .unsatisfied { self.fail("Соединение с Mac прервалось.") }
        }
        connection.start(queue: .main)
    }

    func disconnect() {
        timeout?.cancel()
        timeout = nil
        let connection = connection
        self.connection = nil
        connection?.cancel()
        pending.removeAll()
        sending = false
        supportsExtendedInput = false
        status = .idle
    }

    func send(_ command: PointerCommand) {
        guard status == .connected, let connection else { return }
        if !supportsExtendedInput {
            if case .text = command { return }
            if case .key = command { return }
        }
        guard let bytes = TrackpadMessage.input(command).encoded() else { return }
        guard pending.count < 24 else {
            fail("Связь с Mac слишком медленная. Подключитесь снова.")
            return
        }
        pending.append(bytes)
        sendNext(on: connection)
    }

    private func sendNext(on connection: NWConnection) {
        guard !sending, !pending.isEmpty else { return }
        sending = true
        let bytes = pending.removeFirst()
        TrackpadTransport.send(bytes, on: connection) { [weak self, weak connection] error in
            guard let self, let connection, self.connection === connection else { return }
            self.sending = false
            if error == nil { self.sendNext(on: connection) } else { self.fail("Соединение с Mac прервалось.") }
        }
    }

    private func fail(_ message: String) {
        disconnect()
        status = .failed(message)
    }

    private func waitForMac(_ connection: NWConnection, extended: Bool, remember: Bool) {
        TrackpadTransport.receive(exactly: TrackpadTransport.accepted.count, on: connection) { [weak self, weak connection] bytes in
            guard let self, let connection, self.connection === connection else { return }
            guard bytes == TrackpadTransport.accepted else {
                self.fail("Mac отклонил подключение. Откройте новый QR-код.")
                return
            }
            if remember {
                guard extended else {
                    self.fail("Обновите приложение на Mac, чтобы сохранить пару.")
                    return
                }
                self.rememberMac(on: connection)
            } else {
                self.markConnected(connection, extended: extended)
            }
        }
    }

    private func rememberMac(on connection: NWConnection) {
        let credential = PairingCode()
        let previous: PairingCode?
        do {
            previous = try store.load()
            // Если Mac успеет записать ключ, потеря ответа не помешает подключиться снова.
            try store.save(credential)
            hasRememberedMac = true
        } catch {
            fail("Не удалось сохранить пару в Связке ключей iPhone.")
            return
        }

        guard let bytes = TrackpadMessage.remember(credential).encoded() else {
            restorePair(previous)
            return
        }
        TrackpadTransport.send(bytes, on: connection) { [weak self, weak connection] error in
            guard let self, let connection, self.connection === connection else { return }
            guard error == nil else {
                self.fail("Mac не подтвердил сохранение. Попробуйте подключиться ещё раз или отсканируйте новый QR-код.")
                return
            }
            TrackpadTransport.receive(exactly: 1, on: connection) { [weak self, weak connection] bytes in
                guard let self, let connection, self.connection === connection else { return }
                switch bytes.flatMap(RememberResponse.init) {
                case .saved:
                    self.markConnected(connection, extended: true)
                case .alreadyPaired:
                    self.restorePair(previous, message: "Mac уже запомнил iPhone. Нажмите «Забыть iPhone» на Mac для замены пары.")
                case .storageError:
                    self.restorePair(previous, message: "Mac не смог сохранить пару в Связке ключей.")
                case nil:
                    self.fail("Mac не подтвердил сохранение. Попробуйте подключиться ещё раз или отсканируйте новый QR-код.")
                }
            }
        }
    }

    private func restorePair(_ previous: PairingCode?, message: String = "Не удалось сохранить пару.") {
        do {
            if let previous { try store.save(previous) } else { try store.remove() }
            hasRememberedMac = previous != nil
            fail(message)
        } catch {
            fail("Не удалось восстановить ключ в Связке ключей iPhone. Отсканируйте новый QR-код.")
        }
    }

    private func markConnected(_ connection: NWConnection, extended: Bool) {
        timeout?.cancel()
        timeout = nil
        supportsExtendedInput = extended
        status = .connected
        TrackpadTransport.receive(exactly: 1, on: connection) { [weak self, weak connection] _ in
            guard let self, let connection, self.connection === connection else { return }
            self.fail("Соединение с Mac завершено.")
        }
    }
}
