import BlinkBarCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel

    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var acceptsRisk = false
    @State private var launchesAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("Blink account") {
                switch model.signInStep {
                case .credentials: credentials
                case .code: verification
                case .done: Button("Sign Out", action: model.signOut)
                }
                if let message = model.accountMessage {
                    Text(message).foregroundStyle(.red)
                }
            }
            if model.signInStep == .done { cameras }
            Section("General") {
                Toggle("Press a button to go live", isOn: $model.waitsForButton)
                Picker("Stop live view after", selection: $model.autoStopMinutes) {
                    ForEach(AppModel.autoStopChoices, id: \.self) { minutes in
                        Text(minutes == 1 ? "1 minute" : "\(minutes) minutes").tag(minutes)
                    }
                }
                Toggle("Launch at login", isOn: $launchesAtLogin)
                    .onChange(of: launchesAtLogin) { _, enabled in setLaunchAtLogin(enabled) }
            }
        }
        .formStyle(.grouped)
        .disabled(model.isBusy)
        .overlay { if model.isBusy { ProgressView() } }
        .frame(width: 420, height: 460)
    }

    @ViewBuilder private var credentials: some View {
        TextField("Email", text: $email)
            .textContentType(.username)
        PasswordField(text: $password, onSubmit: signIn)
        Toggle(isOn: $acceptsRisk) {
            Text("I understand and use this app at my own risk")
            Text(
                "Unofficial app, not affiliated with Blink or Amazon. Using it may conflict "
                    + "with Blink's terms, and Blink could restrict your account."
            )
        }
        .toggleStyle(.checkbox)
        Button("Sign In", action: signIn)
            .disabled(!canSignIn)
        Text("Your password is sent to Blink only and is not stored.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private var verification: some View {
        Text("Blink sent you a code by email or SMS.")
        TextField("Code", text: $code)
            .onSubmit(submit)
        HStack {
            Button("Verify", action: submit).disabled(code.isEmpty)
            Button("Cancel", action: model.cancelSignIn)
        }
    }

    private var cameras: some View {
        Section("Camera") {
            Picker(
                "Show",
                selection: Binding(get: { model.selectedID }, set: { if let id = $0 { model.select(id) } })
            ) {
                ForEach(model.cameras) { camera in
                    Text(camera.menuTitle).tag(Optional(camera.id))
                }
            }
            Button("Refresh List", action: model.refreshCameras)
        }
    }

    private var canSignIn: Bool { acceptsRisk && !email.isEmpty && !password.isEmpty }

    private func signIn() {
        guard canSignIn else { return }
        model.signIn(email: email.trimmingCharacters(in: .whitespaces), password: password)
        password = ""
    }

    private func submit() {
        guard !code.isEmpty else { return }
        model.submit(code: code.trimmingCharacters(in: .whitespaces))
        code = ""
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        guard enabled != (SMAppService.mainApp.status == .enabled) else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchesAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

/// A password field with an eye button that reveals the text.
struct PasswordField: View {
    @Binding var text: String
    let onSubmit: () -> Void

    @State private var isRevealed = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack {
            Group {
                if isRevealed {
                    TextField("Password", text: $text)
                } else {
                    SecureField("Password", text: $text)
                }
            }
            .focused($isFocused)
            .onSubmit(onSubmit)
            Button(
                isRevealed ? "Hide password" : "Show password",
                systemImage: isRevealed ? "eye.slash" : "eye"
            ) {
                isRevealed.toggle()
                // The two fields are separate views, so move the focus along.
                Task { isFocused = true }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
        .onChange(of: text) { _, text in
            if text.isEmpty { isRevealed = false }
        }
    }
}

extension Camera {
    var menuTitle: String {
        isOnline ? name : "\(name) (offline)"
    }
}
