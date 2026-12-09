import SwiftUI
import UIKit

struct TrackpadKeyboard: View {
    let send: (PointerCommand) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rejection: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Текст вводится в активное поле на Mac.")
                    .foregroundStyle(.secondary)
                RemoteKeyboardField(send: send) { message in
                    rejection = message
                }
                .frame(minHeight: 44)
                .accessibilityLabel("Ввод на Mac")

                if let rejection {
                    Text(rejection)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle("Клавиатура")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
    }
}

private struct RemoteKeyboardField: UIViewRepresentable {
    let send: (PointerCommand) -> Void
    let report: (String?) -> Void

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.borderStyle = .roundedRect
        field.placeholder = "Введите текст"
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.inlinePredictionType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.delegate = field
        field.addTarget(field, action: #selector(Field.editingChanged), for: .editingChanged)
        updateUIView(field, context: context)
        return field
    }

    func updateUIView(_ uiView: Field, context: Context) {
        uiView.send = send
        uiView.report = report
    }

    static func dismantleUIView(_ uiView: Field, coordinator: ()) {
        uiView.send = nil
        uiView.report = nil
        uiView.delegate = nil
        uiView.resignFirstResponder()
        uiView.text = nil
    }

    final class Field: UITextField, UITextFieldDelegate {
        var send: ((PointerCommand) -> Void)?
        var report: ((String?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, self.send != nil else { return }
                self.becomeFirstResponder()
            }
        }

        override func deleteBackward() {
            if markedTextRange == nil, text?.isEmpty != false {
                report?(nil)
                send?(.key(.backspace))
            } else {
                super.deleteBackward()
            }
        }

        override func unmarkText() {
            super.unmarkText()
            flushCommittedText()
        }

        @objc func editingChanged() {
            flushCommittedText()
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            if markedTextRange != nil {
                unmarkText()
            } else if flushCommittedText() {
                report?(nil)
                send?(.key(.enter))
            }
            return false
        }

        @discardableResult
        private func flushCommittedText() -> Bool {
            guard markedTextRange == nil else { return false }
            guard let value = text, !value.isEmpty else { return true }
            text = nil
            guard value.utf8.count <= PointerCommand.maximumTextBytes else {
                report?("Вставка слишком длинная. Вставьте текст частями.")
                return false
            }
            guard PointerCommand.canSendText(value) else {
                report?("Этот текст не отправлен. Для новой строки используйте Enter.")
                return false
            }
            report?(nil)
            send?(.text(value))
            return true
        }
    }
}
