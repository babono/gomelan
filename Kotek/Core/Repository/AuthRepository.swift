//
//  AuthRepository.swift
//  Kotek
//
//  Who the player is to Supabase: a guest (an anonymous user, created lazily by
//  `SupabaseRepository.userID()` the first time something syncs) or an account
//  signed in to with Apple, Google or both. Google is the way in on Android, so
//  linking it is what carries an iPhone player's gangsa over there. Shared by the welcome screen, where the choice is
//  first made, and
//  Settings, where a guest links up later.
//

import Foundation
import Supabase

nonisolated struct AuthRepository {
    private let remote: SupabaseRepository

    init(remote: SupabaseRepository = SupabaseRepository()) {
        self.remote = remote
    }

    /// What an account can be signed in to with, named as Supabase names them.
    enum Provider: String {
        case apple, google
    }

    /// The Apple ID or Google account is already someone's Kotek account, so
    /// it cannot be linked to this one. Apple's carries the token, so the
    /// switch does not need a second trip through its sheet; Google's page
    /// gives nothing to keep, so there it does.
    enum AccountExists: Error {
        case apple(idToken: String, nonce: String)
        case google
    }

    /// Where Google's page returns to. Android's address too, so Supabase
    /// allows the one for both.
    private static let returnScheme = "me.babono.kotek"
    private static let returnAddress = URL(string: "\(returnScheme)://auth")

    /// What the stored session says is linked: no network, and a link made on
    /// another device since is missing until `fetchProviders`.
    var providers: Set<Provider> {
        Self.providers(remote.client.auth.currentUser?.identities ?? [])
    }

    func fetchProviders() async throws -> Set<Provider> {
        try await Self.providers(remote.client.auth.userIdentities())
    }

    private static func providers(_ identities: [UserIdentity]) -> Set<Provider> {
        Set(identities.compactMap { Provider(rawValue: $0.provider) })
    }

    /// The name on the Google account, which it sends every time — unlike
    /// Apple's, which comes once and is handed over by the button.
    var googleName: String? {
        let metadata = remote.client.auth.currentUser?.userMetadata ?? [:]
        let name = metadata["full_name"]?.stringValue ?? metadata["name"]?.stringValue
        return name?.isEmpty == false ? name : nil
    }

    /// What the player chose on the profile step.
    struct Player {
        var name: String?
        var avatar: String?
    }

    /// Kept in the account's user metadata rather than a table of its own: it
    /// rides along with the session, so a second phone has it the moment it
    /// signs in, and it reads from the keychain offline.
    ///
    /// ponytail: user metadata is private to its owner. A leaderboard will need
    /// a public `profiles` table; copy these two fields into it then.
    var player: Player {
        let metadata = remote.client.auth.currentUser?.userMetadata ?? [:]
        return Player(
            name: metadata["display_name"]?.stringValue,
            avatar: metadata["avatar"]?.stringValue
        )
    }

    /// Merged into the metadata server-side, so nil leaves a field alone.
    /// `display_name` is also what the dashboard's Users list shows.
    func savePlayer(name: String?, avatar: String?) async throws {
        var data: [String: AnyJSON] = [:]
        if let name { data["display_name"] = .string(name) }
        if let avatar { data["avatar"] = .string(avatar) }
        guard !data.isEmpty else { return }
        try await remote.client.auth.update(user: UserAttributes(data: data))
    }

    /// Sign in with an Apple ID token. From the welcome screen there is
    /// nothing local to keep, so it signs in directly rather than minting an
    /// anonymous user only to throw it away.
    func signInWithApple(idToken: String, nonce: String) async throws {
        try await remote.client.auth.signInWithIdToken(
            credentials: OpenIDConnectCredentials(provider: .apple, idToken: idToken, nonce: nonce)
        )
    }

    /// Add the Apple ID to whoever is signed in, so the user id — and every
    /// row already uploaded under it — stays the same. A guest is made first
    /// if they never got as far as the network, because signing straight in
    /// would fold this phone's guest progress into an existing account instead
    /// of asking; an account never is (see `linkGoogle`).
    func linkApple(idToken: String, nonce: String) async throws {
        _ = try await remote.userID()
        do {
            try await remote.client.auth.linkIdentityWithIdToken(
                credentials: OpenIDConnectCredentials(provider: .apple, idToken: idToken, nonce: nonce)
            )
        } catch let error as AuthError where error.errorCode == .identityAlreadyExists {
            throw AccountExists.apple(idToken: idToken, nonce: nonce)
        }
    }

    /// Sign in on Google's page. `choosing` has it ask which account even when
    /// the browser knows only one: after signing out, or a refusal to link,
    /// the player may well want the other.
    func signInWithGoogle(choosing: Bool = true) async throws {
        try await remote.client.auth.signInWithOAuth(
            provider: .google,
            redirectTo: Self.returnAddress,
            queryParams: choosing ? Self.askWhichAccount : []
        ) { page in
            try await Self.answer(from: page)
        }
    }

    /// Add Google to whoever is signed in, keeping the user id and with it
    /// every row already uploaded. A guest is made first if they never got as
    /// far as the network; an account never is — with its session gone, that
    /// would tie the player's Google to an empty guest (see `allowGuests`).
    func linkGoogle() async throws {
        _ = try await remote.userID()
        let link = try await remote.client.auth.getLinkIdentityURL(
            provider: .google,
            redirectTo: Self.returnAddress,
            queryParams: Self.askWhichAccount
        )
        try await remote.client.auth.session(from: Self.answer(from: link.url))
    }

    private static let askWhichAccount: [(name: String, value: String?)] = [("prompt", "select_account")]

    /// The address Google's page came back with. What went wrong is in it, and
    /// two of those are not failures: an account in use, and "Cancel" on the
    /// page itself.
    @MainActor
    private static func answer(from page: URL) async throws -> URL {
        let url = try await WebSignIn.open(page, returningTo: returnScheme)
        // Supabase puts errors in the query, the fragment or both.
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var fragment = URLComponents()
        fragment.percentEncodedQuery = parts?.percentEncodedFragment
        let items = (parts?.queryItems ?? []) + (fragment.queryItems ?? [])
        let problems = items.filter { ["error", "error_code"].contains($0.name) }.compactMap(\.value)
        if problems.contains("identity_already_exists") || problems.contains("email_exists") {
            throw AccountExists.google
        }
        if problems.contains("access_denied") { throw WebSignIn.Closed() }
        return url
    }

    /// Leave the guest behind and become the account that already exists.
    /// The guest's rows stay on the server under a user nobody can sign in as.
    func switchAccount(to existing: AccountExists) async throws {
        switch existing {
        case let .apple(idToken, nonce):
            await signOut()
            try await remote.client.auth.signInWithIdToken(
                credentials: OpenIDConnectCredentials(provider: .apple, idToken: idToken, nonce: nonce)
            )
        case .google:
            // No signing out first: the page can still be closed, and the new
            // session replaces the guest's only once there is one.
            try await signInWithGoogle(choosing: false)
        }
    }

    /// Delete the account and everything under it, server-side — the client
    /// cannot delete its own user. See `supabase/functions/delete-account`.
    /// The session is dead afterwards, so it is dropped here too.
    ///
    /// `code` is nil when Apple is not linked, and there is nothing there to
    /// revoke.
    func deleteAccount(appleAuthorizationCode code: String?) async throws {
        try await remote.client.functions.invoke(
            "delete-account",
            options: FunctionInvokeOptions(body: code.map { ["authorization_code": $0] } ?? [:])
        )
        await signOut()
    }

    /// Whether anyone is signed in, guests included. Not `userID()`, which
    /// would make a guest to find out.
    var hasSession: Bool {
        remote.client.auth.currentSession != nil
    }

    /// See `SupabaseRepository.guestsAllowed`.
    func allowGuests(_ allowed: Bool) {
        remote.allowGuests(allowed)
    }

    /// Forget the session on this phone.
    ///
    /// Local scope: other devices signed in to the same account stay signed in.
    /// Errors are dropped because the SDK removes the stored session BEFORE it
    /// tells the server, so offline the sign-out has still happened here — the
    /// server's copy simply expires.
    func signOut() async {
        try? await remote.client.auth.signOut(scope: .local)
    }
}
