import AuthenticationServices
import SwiftUI

/// Settings section for the optional Streamy account: sign in with Apple or Google, sign out, or delete the account.
struct AccountSection: View {
    var account = StreamyAccount.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmingDelete = false
    @State private var deleted = false

    var body: some View {
        Section {
            if let user = account.user {
                LabeledContent("Signed in as", value: user.displayName)
                if user.name != nil, !user.email.isEmpty { LabeledContent("Email", value: user.email) }
                Button("Sign Out", role: .destructive) { Task { await account.signOut() } }
                    .disabled(account.isDeleting)
                Button(role: .destructive) { confirmingDelete = true } label: {
                    HStack {
                        Text(account.isDeleting ? "Deleting Account…" : "Delete Account")
                        if account.isDeleting { Spacer(); ProgressView() }
                    }
                }
                .disabled(account.isDeleting)
            } else {
                SignInWithAppleButton(.continue) { account.prepareAppleRequest($0) } onCompletion: { result in
                    Task { await account.completeAppleSignIn(result) }
                }
                .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
                .frame(height: 44)
                .disabled(account.isSigningIn)
                Button(account.isSigningIn ? "Signing In…" : "Continue with Google") {
                    Task { await account.signIn() }
                }
                .disabled(account.isSigningIn)
            }
            if let error = account.error { Text(error).foregroundStyle(.red) }
        } header: {
            Text("Streamy Account")
        } footer: {
            Text(account.user == nil
                 ? "Sign in to keep your library and settings on every device and to get direct links to titles. Until then, they stay on this device."
                 : "Your account keeps your library and settings with you on every device. Signing out returns to the sign-in screen.")
        }
        .confirmationDialog("Delete your Streamy account?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Account", role: .destructive) {
                Task { deleted = await account.deleteAccount() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes your account and everything synced to it: your watchlist, history, settings, devices and Watch Party rooms. You’ll sign in once more to confirm. This can’t be undone.")
        }
        .alert("Your account was deleted", isPresented: $deleted) {
            Button("OK") {}
        } message: {
            Text("Everything synced to your Streamy account has been removed.")
        }
    }
}
