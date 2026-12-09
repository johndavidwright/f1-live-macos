import SwiftUI

@MainActor
private final class OpenF1CredentialDraft: ObservableObject {
    @Published var clientID = ""
    @Published var clientSecret = ""
}

struct OpenF1SettingsSection: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var controller: OpenF1AccountController
    @StateObject private var draft = OpenF1CredentialDraft()

    var body: some View {
        Section {
            Text("Optional: connect your own paid OpenF1 account for live timing.")
                .font(.callout)
            if !controller.requiresAuthorization { credentialFields }
            if controller.isBusy { ProgressView().controlSize(.small) }
            Label(controller.statusMessage,
                  systemImage: controller.errorMessage != nil ? "exclamationmark.triangle" : controller.isConnected ? "checkmark.circle" : "lock")
                .font(.caption)
                .foregroundStyle(controller.errorMessage != nil ? Color.orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !controller.isLoaded, controller.errorMessage != nil {
                HStack {
                    Button(controller.requiresAuthorization ? "Authorize Saved Credentials" : "Retry Keychain Access") {
                        Task {
                            let authorized = await controller.authorizeSavedCredentials()
                            draft.clientID = controller.clientID
                            if authorized { await store.openF1CredentialsChanged() }
                        }
                    }
                    if controller.requiresAuthorization {
                        Spacer()
                        Button("Remove Credentials", role: .destructive) {
                            Task {
                                if await controller.removeCredentials() {
                                    draft.clientID = ""
                                    draft.clientSecret = ""
                                    await store.openF1CredentialsChanged()
                                }
                            }
                        }
                    }
                }
            }
            Link("Get OpenF1 credentials…", destination: SupportLinks.openF1Account)
                .font(.caption)
        } header: {
            Text("OpenF1 Live Timing")
        } footer: {
            Text("Use the personal API credentials provided by OpenF1. Your subscription is managed by OpenF1. F1 Live remains free, and credentials stay in this Mac’s Keychain.")
        }
        .disabled(controller.isBusy)
        .task {
            await controller.refreshStatus()
            if draft.clientID.isEmpty { draft.clientID = controller.clientID }
        }
        .onDisappear { draft.clientSecret = "" }
    }

    private var credentialFields: some View {
        Group {
            TextField("Client ID", text: $draft.clientID)
                .autocorrectionDisabled()
            SecureField("Client Secret", text: $draft.clientSecret,
                        prompt: Text(controller.hasCredentials ? "Saved in Keychain" : "Enter your Client Secret"))
            HStack {
                Button("Save & Test Connection") {
                    Task {
                        let secret = draft.clientSecret
                        let saved = await controller.saveAndTest(clientID: draft.clientID, clientSecret: secret)
                        if saved {
                            draft.clientID = controller.clientID
                            draft.clientSecret = ""
                            await store.openF1CredentialsChanged()
                        }
                    }
                }
                .disabled(!canSave || controller.isBusy)
                Spacer()
                if controller.hasCredentials {
                    Button("Remove Credentials", role: .destructive) {
                        Task {
                            if await controller.removeCredentials() {
                                draft.clientID = ""
                                draft.clientSecret = ""
                                await store.openF1CredentialsChanged()
                            }
                        }
                    }
                    .disabled(controller.isBusy)
                }
            }
        }
    }

    private var canSave: Bool {
        let id = draft.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        return !id.isEmpty && (!draft.clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (controller.hasCredentials && id == controller.clientID))
    }
}
