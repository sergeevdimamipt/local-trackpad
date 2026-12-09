import AppKit
import SwiftUI

@main
struct LocalTrackpadMacApp: App {
    var body: some Scene {
        Window("Тачпад для Mac", id: "trackpad") {
            HostView()
        }
        .windowResizability(.contentSize)
    }
}

private struct HostView: View {
    @StateObject private var host = TrackpadHost(onCommand: PointerControl.apply)
    @State private var allowed = PointerControl.isAllowed

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "trackpad")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Тачпад для Mac").font(.title2.bold())
                Text("iPhone и Mac должны быть в одной сети Wi-Fi.")
                    .foregroundStyle(.secondary)
            }
            Divider()
            if allowed {
                connectionDetails
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Разрешите управление Mac").font(.headline)
                    Text("Включите «Тачпад для Mac» в разделе «Конфиденциальность и безопасность → Универсальный доступ».")
                        .foregroundStyle(.secondary)
                    Button("Разрешить управление") {
                        PointerControl.requestAccess()
                        if !PointerControl.isAllowed,
                           let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(settings)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                if case .failed(let reason) = host.status {
                    Text(reason).foregroundStyle(.secondary)
                }
            }
            if host.hasRememberedPhone {
                Divider()
                Button("Забыть iPhone", role: .destructive, action: host.forgetPhone)
            }
        }
        .padding(26)
        .frame(width: 368)
        .onAppear { refreshPermission(resumeRemembered: true) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermission()
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            refreshPermission()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            host.stop()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            refreshPermission(resumeRemembered: true)
        }
        .onDisappear { host.stop() }
    }

    private func refreshPermission(resumeRemembered: Bool = false) {
        let currentPermission = PointerControl.isAllowed
        let permissionChanged = currentPermission != allowed
        if permissionChanged {
            allowed = currentPermission
            if !currentPermission { host.stop() }
        }
        if currentPermission && (permissionChanged || resumeRemembered) {
            host.resumeRemembered()
        }
    }

    @ViewBuilder
    private var connectionDetails: some View {
        switch host.status {
        case .stopped:
            connectionButtons
        case .starting:
            ProgressView("Подготовка подключения…")
        case .readyForRemembered:
            Label("Ожидаем сохранённый iPhone", systemImage: "iphone")
            startButton
        case .pairing(let code):
            VStack(alignment: .leading, spacing: 12) {
                Text("Отсканируйте код в приложении на iPhone. Код действует две минуты.")
                    .foregroundStyle(.secondary)
                if let image = PairingImage.render(code) {
                    Image(decorative: image, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 236, height: 236)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("QR-код для подключения iPhone")
                }
                Button("Отменить", action: host.disconnect)
            }
        case .connected:
            Label("iPhone подключён", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Button("Отключить", action: host.disconnect)
        case .failed(let reason):
            Text(reason).foregroundStyle(.secondary)
            connectionButtons
        }
    }

    @ViewBuilder
    private var connectionButtons: some View {
        if host.hasRememberedPhone {
            Button("Ожидать iPhone", action: host.resumeRemembered)
                .buttonStyle(.borderedProminent)
        }
        startButton
    }

    private var startButton: some View {
        Button("Показать QR-код", action: host.start)
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
    }
}
