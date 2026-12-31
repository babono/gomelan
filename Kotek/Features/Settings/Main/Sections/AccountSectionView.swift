//
//  AccountSectionView.swift
//  Kotek
//
//  Settings card for the account: a guest signs in here, an account links
//  whichever of Apple and Google it lacks and signs out here, and either
//  can delete theirs.
//

import SwiftUI

struct AccountSectionView: View {
    @Bindable var viewModel: SettingsViewModel

    private var app: AppState {
        viewModel.app
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if app.account == .signedIn {
                HStack(spacing: 14) {
                    AvatarView(avatar: app.playerAvatar, size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.playerName ?? String(localized: "No name yet"))
                            .font(.serif(22))
                            .foregroundStyle(Theme.heading)
                        if let signedInWith {
                            Text(signedInWith)
                                .font(.sans(13))
                                .foregroundStyle(Theme.cream.opacity(0.62))
                        }
                    }
                }
                // Google may have been linked on another device.
                .task { try? await app.refreshProviders() }

                FlowLayout(spacing: 10) {
                    AppButton(title: "Edit profile", systemImage: "person.crop.circle", size: .compact) {
                        app.openProfileSetup(returnTo: .settings)
                    }
                    AppButton(title: "Sign out", systemImage: "rectangle.portrait.and.arrow.right", size: .compact) {
                        viewModel.showSignOutConfirm = true
                    }
                }

                // The one they don't have yet. Android signs in with Google
                // only, so linking it is the way there.
                if app.providers == [.apple] {
                    linkRow("Link Google to use this account on Android too.") {
                        GoogleSignInButton(title: "Link Google", size: .compact) {
                            Task { await app.linkGoogle(from: .settings) }
                        }
                    }
                } else if app.providers == [.google] {
                    // "Continue", not "Link Apple": Apple allows its button
                    // only its own words, so the line beside it says it.
                    linkRow("Link your Apple ID to sign in with either one.") {
                        appleLinkButton()
                    }
                }
            } else {
                // Said plainly, because nothing else will say it: a guest
                // finds out only this phone could open their progress the
                // day they delete the app.
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "sparkle")
                        .font(.symbol(16, weight: .medium))
                        .foregroundStyle(Theme.gold)
                        .frame(width: 38, height: 38)
                        .overlay(Circle().strokeBorder(
                            Theme.cream.opacity(0.4),
                            style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                        ))
                    Text(
                        "You're playing as a guest. Sign in and I'll keep your gangsa, kotek and progress on all your devices."
                    )
                    .font(.sans(14))
                    .foregroundStyle(Theme.cream.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(
                        Theme.cream.opacity(0.15),
                        lineWidth: 1
                    ))
                }

                // Under the bubble, at its right edge: beside the words it
                // squeezed them into a column, and inside the bubble it read
                // as part of the message rather than the thing to tap.
                HStack(spacing: 10) {
                    appleLinkButton(signIn: true)
                    GoogleSignInButton(size: .compact, signIn: true) {
                        Task { await app.linkGoogle(from: .settings) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }

            if let error = app.accountError {
                Text(error)
                    .font(.sans(13))
                    .foregroundStyle(Theme.miss)
            }

            SettingsGroup(header: "General") {
                // Kotek's page in the Settings app, where iOS lists Language
                // for any app with more than one. That page is as deep as an
                // app may link: the language list itself is one tap further,
                // and only private URLs (rejected in review) reach it.
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    SettingsRow(title: "Language", divider: false) {
                        HStack(spacing: 6) {
                            Text(verbatim: Self.languageName)
                                .font(.sans(14))
                                .foregroundStyle(Theme.stone)
                            Image(systemName: "chevron.right")
                                .font(.symbol(12, weight: .semibold))
                                .foregroundStyle(Theme.stone)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.appPlain)
            }
            .padding(.top, 10)

            SettingsGroup(header: "About") {
                SettingsRow(title: "Version", subtitle: "Kotek \(Self.version)", divider: false) { EmptyView() }
            }

            // Same treatment as deleting a gangsa: red, apart, and behind a
            // confirmation. Last on the page and for guests as well, whose
            // gangsa and records are on the server too — so a guest meets
            // signing in first.
            AppButton(
                title: "Delete account",
                systemImage: "trash",
                size: .compact,
                tint: Theme.miss,
                role: .destructive
            ) {
                viewModel.showDeleteAccountConfirm = true
            }
            .padding(.top, 4)
        }
    }

    private func linkRow(_ reason: LocalizedStringKey, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 14) {
            Text(reason)
                .font(.sans(14))
                .foregroundStyle(Theme.cream.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            button()
        }
    }

    private func appleLinkButton(signIn: Bool = false) -> some View {
        AppleSignInButton(
            onToken: { token, nonce, name in
                Task { await app.linkApple(idToken: token, nonce: nonce, fullName: name, from: .settings) }
            },
            onError: { _ in
                app.accountError = String(localized: "Couldn't link your Apple ID. Try again.")
            },
            size: .compact,
            signIn: signIn
        )
    }

    /// What is really linked. Nothing until it is known.
    private var signedInWith: LocalizedStringKey? {
        switch app.providers {
        case [.apple]: "Signed in with Apple"
        case [.google]: "Signed in with Google"
        case [.apple, .google]: "Apple and Google linked"
        default: nil
        }
    }

    /// The app's language, named in itself: "Bahasa Indonesia", "English".
    /// Indonesian by hand: Foundation names it "Indonesia", the country.
    private static var languageName: String {
        let code = Bundle.main.preferredLocalizations.first ?? "en"
        if code == "id" { return "Bahasa Indonesia" }
        let name = Locale(identifier: code).localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
}
