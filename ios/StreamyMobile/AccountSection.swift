import SwiftUI

/// Settings section for the optional Streamy account.
struct AccountSection: View {
    var account = StreamyAccount.shared

    var body: some View {
        Section {
            if let user = account.user {
                LabeledContent("Signed in as", value: user.displayName)
                if user.name != nil { LabeledContent("Email", value: user.email) }
                Button("Sign Out", role: .destructive) { account.signOut() }
            } else {
                Button(account.isSigningIn ? "Signing In…" : "Sign In or Create Account") {
                    Task { await account.signIn() }
                }
                .disabled(account.isSigningIn)
            }
            if let error = account.error { Text(error).foregroundStyle(.red) }
        } header: {
            Text("Streamy Account")
        } footer: {
            Text("Optional for now. Your account will carry your library to Streamy on other devices, including Android.")
        }
    }
}
