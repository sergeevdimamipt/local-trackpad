import SwiftUI

@main
struct LocalTrackpadPhoneApp: App {
    var body: some Scene {
        WindowGroup { PhoneView() }
    }
}

private struct PhoneView: View {
    @StateObject private var client = TrackpadClient()
    @Environment(\.scenePhase) private var scenePhase
    @State private var scanning = false
    @State private var keyboardOpen = false
    @State private var rememberMac = false
    @State private var cameraError: String?
    @State private var manualCode = ""

    var body: some View {
        Group {
            if client.status == .connected {
                controls
            } else {
                connection
            }
        }
        .padding(20)
        .background(Color(uiColor: .systemGroupedBackground))
        .sheet(isPresented: $scanning) {
            NavigationStack {
                QRScanner { code in
                    guard scanning else { return }
                    scanning = false
                    connectFromQR(code)
                } onError: { error in
                    guard scanning else { return }
                    scanning = false
                    cameraError = error
                }
                .navigationTitle("QR-код с Mac")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Отмена") { scanning = false }
                    }
                }
            }
        }
        .sheet(isPresented: $keyboardOpen) {
            TrackpadKeyboard(send: client.send)
        }
        .onChange(of: client.status) { _, status in
            if status != .connected { keyboardOpen = false }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                keyboardOpen = false
                manualCode = ""
                client.disconnect()
            }
        }
    }

    private var connection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "trackpad")
                    .font(.system(size: 42, weight: .medium))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Тачпад").font(.largeTitle.bold())
                Text(client.hasRememberedMac
                    ? "Откройте «Тачпад для Mac». Оба устройства должны быть в одной сети Wi-Fi."
                    : "Откройте «Тачпад для Mac» и покажите QR-код. Подключите оба устройства к одной сети Wi-Fi.")
                    .foregroundStyle(.secondary)

                if client.status == .connecting {
                    ProgressView("Подключаемся к Mac…")
                    Button("Отменить", action: client.disconnect)
                } else {
                    if case .failed(let reason) = client.status {
                        Text(reason).foregroundStyle(.secondary)
                    }
                    if let cameraError {
                        Text(cameraError).foregroundStyle(.secondary)
                    }
                    if client.hasRememberedMac {
                        Button(action: client.connectRemembered) {
                            Label("Подключиться к Mac", systemImage: "macbook")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        Divider()
                    }

                    Toggle("Запомнить этот Mac", isOn: $rememberMac)
                    if client.hasRememberedMac {
                        scanButton.buttonStyle(.bordered)
                    } else {
                        scanButton.buttonStyle(.borderedProminent)
                    }

                    DisclosureGroup("Ввести содержимое QR-кода") {
                        TextField("Код подключения", text: $manualCode)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(.vertical, 8)
                        Button("Подключиться") {
                            let code = manualCode
                            manualCode = ""
                            cameraError = nil
                            connectFromQR(code)
                        }
                        .disabled(manualCode.isEmpty)
                    }
                }
            }
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity)
            .padding(.top, 40)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var scanButton: some View {
        Button {
            cameraError = nil
            scanning = true
        } label: {
            Label("Сканировать QR-код", systemImage: "qrcode.viewfinder")
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
    }

    private func connectFromQR(_ code: String) {
        client.connect(code, remember: rememberMac)
        rememberMac = false
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Mac подключён", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Отключить", action: client.disconnect)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(.quaternary)
                VStack(spacing: 5) {
                    Text("Один палец — курсор и клик")
                    Text("Два пальца — прокрутка")
                    if client.supportsExtendedInput {
                        Text("Три или четыре — рабочие столы и окна")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
                TrackpadSurface(supportsExtendedInput: client.supportsExtendedInput, send: client.send)
                    .accessibilityLabel("Поверхность тачпада")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 10) {
                clickButton("Левый клик", .leftClick)
                clickButton("Правый клик", .rightClick)
                if client.supportsExtendedInput {
                    Button("Клавиатура", systemImage: "keyboard") {
                        keyboardOpen = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
        }
    }

    private func clickButton(_ title: LocalizedStringKey, _ command: PointerCommand) -> some View {
        Button { client.send(command) } label: {
            Text(title).frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.bordered)
    }
}
