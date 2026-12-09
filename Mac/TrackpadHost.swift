import Combine
import Foundation
import Network

final class TrackpadHost: ObservableObject {
    enum Status: Equatable {
        case stopped, starting, pairing(PairingCode), readyForRemembered, connected, failed(String)
    }

    private struct ListenerMode {
        let code: PairingCode
        let deadline: TimeInterval?

        var isRemembered: Bool { deadline == nil }
        var remainingTime: TimeInterval? { deadline.map { $0 - ProcessInfo.processInfo.systemUptime } }
    }

    @Published private(set) var status = Status.stopped
    @Published private(set) var hasRememberedPhone = false
    private var listener: NWListener?
    private var closingListener: NWListener?
    private var nextMode: ListenerMode?
    private var controller: NWConnection?
    private var timeout: DispatchWorkItem?
    private var forgetFailed = false
    private let store: RememberedPeerStore
    private let onCommand: (PointerCommand) -> Void

    init(store: RememberedPeerStore = KeychainPeerStore(account: "iphone"),
         onCommand: @escaping (PointerCommand) -> Void) {
        self.store = store
        self.onCommand = onCommand
    }

    func start() {
        listen(ListenerMode(code: PairingCode(), deadline: ProcessInfo.processInfo.systemUptime + 120))
    }

    func resumeRemembered() {
        switch status {
        case .stopped, .failed:
            guard !forgetFailed else { return }
            do {
                let code = try store.load()
                hasRememberedPhone = code != nil
                if let code {
                    listen(ListenerMode(code: code, deadline: nil))
                }
            } catch {
                fail("Не удалось прочитать сохранённую пару в Связке ключей.")
            }
        default: break
        }
    }

    func disconnect() {
        stop()
        resumeRemembered()
    }

    func forgetPhone() {
        stop()
        do {
            try store.remove()
            forgetFailed = false
            hasRememberedPhone = false
        } catch {
            forgetFailed = true
            hasRememberedPhone = true
            status = .failed("Не удалось удалить ключ. Подключение остановлено. Повторите «Забыть iPhone».")
        }
    }

    func stop() {
        nextMode = nil
        timeout?.cancel()
        timeout = nil
        closeListener()
        let controller = controller
        self.controller = nil
        controller?.cancel()
        status = .stopped
    }

    private func listen(_ mode: ListenerMode) {
        stop()
        status = .starting
        if closingListener == nil {
            startListener(mode)
        } else {
            // Bonjour может переименовать новый сервис, пока прежний ещё снимается с публикации.
            nextMode = mode
        }
    }

    private func closeListener() {
        guard let listener else { return }
        self.listener = nil
        closingListener = listener
        listener.cancel()
    }

    private func startListener(_ mode: ListenerMode) {
        if let remaining = mode.remainingTime, remaining <= 0 {
            pairingEnded("Срок действия QR-кода истёк.")
            return
        }
        do {
            let listener = try NWListener(using: TrackpadTransport.parameters(for: mode.code))
            self.listener = listener
            listener.service = .init(name: mode.code.serviceName, type: PairingCode.serviceType)
            listener.serviceRegistrationUpdateHandler = { [weak self, weak listener] change in
                guard let self, let listener, self.listener === listener, self.status == .starting else { return }
                if case let .add(endpoint) = change {
                    guard case let .service(name, _, _, _) = endpoint, name == mode.code.serviceName else {
                        self.fail("Не удалось опубликовать адрес тачпада. Попробуйте ещё раз.")
                        return
                    }
                    self.timeout?.cancel()
                    self.timeout = nil
                    if let remaining = mode.remainingTime {
                        guard remaining > 0 else {
                            self.pairingEnded("Срок действия QR-кода истёк.")
                            return
                        }
                        self.status = .pairing(mode.code)
                        self.armTimeout(seconds: remaining) { [weak self] in
                            self?.pairingEnded("Срок действия QR-кода истёк.")
                        }
                    } else {
                        self.status = .readyForRemembered
                    }
                }
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener else { return }
                if case .cancelled = state, self.closingListener === listener {
                    self.closingListener = nil
                    if let nextMode = self.nextMode {
                        self.nextMode = nil
                        self.startListener(nextMode)
                    }
                } else if self.listener === listener {
                    switch state {
                    case .failed, .waiting:
                        self.fail("Не удалось открыть подключение. Проверьте локальную сеть.")
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener else {
                    connection.cancel()
                    return
                }
                self.accept(connection, mode: mode)
            }
            armTimeout(seconds: 10) { [weak self] in
                self?.fail("Не удалось опубликовать адрес тачпада в локальной сети.")
            }
            listener.start(queue: .main)
        } catch {
            fail("Не удалось запустить подключение.")
        }
    }

    private func armTimeout(seconds: Double, action: @escaping () -> Void) {
        timeout?.cancel()
        let work = DispatchWorkItem(block: action)
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func fail(_ message: String) {
        stop()
        status = .failed(message)
    }

    private func pairingEnded(_ message: String) {
        if hasRememberedPhone && !forgetFailed {
            disconnect()
        } else {
            fail(message)
        }
    }

    private func accept(_ connection: NWConnection, mode: ListenerMode) {
        guard controller == nil else {
            connection.cancel()
            return
        }
        switch status {
        case .pairing, .readyForRemembered: break
        default:
            connection.cancel()
            return
        }
        controller = connection

        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self, weak connection] in
            guard let self, let connection, self.controller === connection, self.status != .connected else { return }
            self.controllerEnded(mode)
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.controller === connection else { return }
            switch state {
            case .ready:
                if let remaining = mode.remainingTime, remaining <= 0 {
                    self.pairingEnded("Срок действия QR-кода истёк.")
                    return
                }
                guard TrackpadTransport.usesPairingKey(connection) else {
                    self.controllerEnded(mode)
                    return
                }
                self.timeout?.cancel()
                self.timeout = nil
                self.status = .connected
                self.closeListener()
                let extended = TrackpadTransport.supportsExtendedInput(connection)
                TrackpadTransport.send(TrackpadTransport.accepted, on: connection) { [weak self, weak connection] error in
                    guard let self, let connection, self.controller === connection else { return }
                    if error == nil {
                        self.receive(from: connection, mode: mode, extended: extended)
                    } else {
                        self.disconnect()
                    }
                }
            case .failed, .cancelled, .waiting:
                self.controllerEnded(mode)
            default: break
            }
        }
        connection.pathUpdateHandler = { [weak self, weak connection] path in
            guard let self, let connection, self.controller === connection, self.status == .connected else { return }
            if path.status == .unsatisfied { self.disconnect() }
        }
        connection.start(queue: .main)
    }

    private func controllerEnded(_ mode: ListenerMode) {
        // После ошибки TLS новый сеанс требует нового NWListener.
        if status == .connected || mode.isRemembered {
            disconnect()
        } else {
            listen(mode)
        }
    }

    private func receive(from connection: NWConnection, mode: ListenerMode, extended: Bool) {
        TrackpadTransport.receiveMessage(on: connection, extended: extended) { [weak self, weak connection] message in
            guard let self, let connection, self.controller === connection else { return }
            switch message {
            case .input(let command):
                self.onCommand(command)
                if self.controller === connection {
                    self.receive(from: connection, mode: mode, extended: extended)
                }
            case .remember(let code):
                guard !mode.isRemembered, code.serviceName != mode.code.serviceName,
                      code.secret != mode.code.secret else {
                    self.disconnect()
                    return
                }
                let response = self.remember(code)
                TrackpadTransport.send(response.bytes, on: connection) { [weak self, weak connection] error in
                    guard let self, let connection, self.controller === connection else { return }
                    if error == nil {
                        self.receive(from: connection, mode: mode, extended: extended)
                    } else {
                        self.disconnect()
                    }
                }
            case nil:
                self.disconnect()
            }
        }
    }

    private func remember(_ code: PairingCode) -> RememberResponse {
        guard !forgetFailed else { return .storageError }
        do {
            if try store.load() != nil {
                hasRememberedPhone = true
                return .alreadyPaired
            }
            try store.save(code)
            hasRememberedPhone = true
            return .saved
        } catch {
            return .storageError
        }
    }
}
