import SwiftUI

/// Settings section for the optional Streamy account.
struct AccountSection: View {
    var account = StreamyAccount.shared

    var body: some View {
        Section {
            if let user = account.user {
                LabeledContent("Signed in as", value: user.displayName)
                if user.name != nil { LabeledContent("Email", value: user.email) }
                Button("Sign Out", role: .destructive) { Task { await account.signOut() } }
            } else {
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
    }
}
