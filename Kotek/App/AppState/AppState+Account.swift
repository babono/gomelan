//
//  AppState+Account.swift
//  Kotek
//
//  Guest, Apple or Google: the choice on the welcome screen, linking up from
//  Settings, signing out, and the one-time v2 reset. Nothing talks to Supabase
//  until the choice is made — see `startSync`.
//

import FactoryKit
import Foundation
import OSLog

extension AppState {
    enum Account: String {
        case guest
        /// With Apple, Google or both (`providers`). Saved as "apple", from when
        /// that was the only one: phones out there hold that word, and another
        /// would forget everyone who is signed in.
        case signedIn = "apple"
    }

    /// Bumped when local data from an older release must not survive the
    /// update. 2: v1 progress was dropped wholesale rather than migrated into
    /// the accounts v2 introduced.
    private static let dataEpoch = 2

    // MARK: - Launch

    /// Run from `init`, BEFORE the profiles are loaded, so a reset launch reads
    /// an empty store instead of loading the old one and then clearing it.
    /// Static for the same reason: `self` is not initialised yet.
    ///
    /// Also fires on a fresh install, where it is what stops a session left in
    /// the keychain — which outlives deleting the app — from quietly signing a
    /// new "guest" back in as whoever used the phone before.
    static func resetLocalDataIfStale() {
        guard Defaults.int("dataEpoch", 1) < dataEpoch else { return }
        ProfileStore.reset()
        KotekanStore.reset()
        InstrumentPhotoStore.reset()
        syncedInstrumentIDs = []
        Defaults.set("dataEpoch", dataEpoch)
        Defaults.set("account", "")
        // ponytail: not awaited. The SDK drops the stored session before its
        // first suspension, long before anyone can get past the splash and
        // pick guest — and awaiting it would hold the launch on a network call.
        Task { await Container.shared.authRepository().signOut() }
    }

    /// The network half of launch, deferred until there is someone to sync as.
    /// Before the choice, fetching the catalogue would sign in anonymously and
    /// leave an orphaned guest behind every player who goes on to pick Apple.
    func startSync() {
        Task {
            await refreshCatalogue()
            await syncInstruments()
        }
    }

    // MARK: - The Choice

    func continueAsGuest() {
        setAccount(.guest)
        startSync()
        begin()
    }

    /// From the welcome screen. Nothing is on the phone yet, so there is no
    /// guest to link and nothing to warn about.
    func signInWithApple(idToken: String, nonce: String, fullName: String?) async {
        accountError = nil
        accountBusy = String(localized: "Signing in…")
        defer { accountBusy = nil }
        do {
            try await auth.signInWithApple(idToken: idToken, nonce: nonce)
            setAccount(.signedIn)
            startSync()
            await didSignIn(fullName: fullName, returnTo: nil)
        } catch {
            accountError = String(localized: "Couldn't sign in with Apple. Check your connection and try again.")
            log.error("apple sign-in failed: \(error.localizedDescription)")
        }
    }

    /// The same, on Google's page.
    func signInWithGoogle() async {
        accountError = nil
        accountBusy = String(localized: "Signing in…")
        defer { accountBusy = nil }
        do {
            try await auth.signInWithGoogle()
            setAccount(.signedIn)
            startSync()
            await didSignIn(fullName: auth.googleName, returnTo: nil)
        } catch is WebSignIn.Closed {
        } catch {
            accountError = String(localized: "Couldn't sign in with Google. Check your connection and try again.")
            log.error("google sign-in failed: \(error.localizedDescription)")
        }
    }

    /// Attach the Apple ID, keeping everything: to a guest, or to an account
    /// that has only Google so far — or signing in with Apple on a new iPhone
    /// would open a second, empty account. `origin` is the screen it was asked
    /// from — Settings, or the results screen's prompt — and where the player
    /// lands again afterwards.
    func linkApple(idToken: String, nonce: String, fullName: String?, from origin: Route) async {
        let wasGuest = account == .guest
        accountError = nil
        accountBusy = String(localized: "Linking…")
        defer { accountBusy = nil }
        linkOrigin = origin
        do {
            try await auth.linkApple(idToken: idToken, nonce: nonce)
            if wasGuest {
                setAccount(.signedIn)
                await didSignIn(fullName: fullName, returnTo: origin)
            } else {
                loadPlayer()
            }
        } catch let existing as AuthRepository.AccountExists {
            guard !wasGuest else {
                pendingSwitch = existing
                return
            }
            if await !isLinkedAlready(.apple) {
                accountError = String(localized: "That Apple ID is already used by another Kotek account.")
            }
        } catch {
            accountError = String(localized: "Couldn't link your Apple ID. Check your connection and try again.")
            log.error("apple link failed: \(error.localizedDescription)")
        }
    }

    /// Attach Google, to a guest as `linkApple` does, or to an account that
    /// has only Apple so far — which is how an iPhone player gets to their
    /// gangsa on Android.
    func linkGoogle(from origin: Route) async {
        let wasGuest = account == .guest
        accountError = nil
        accountBusy = String(localized: "Linking…")
        defer { accountBusy = nil }
        linkOrigin = origin
        do {
            try await auth.linkGoogle()
            if wasGuest {
                setAccount(.signedIn)
                await didSignIn(fullName: auth.googleName, returnTo: origin)
            } else {
                loadPlayer()
            }
        } catch is WebSignIn.Closed {
        } catch let existing as AuthRepository.AccountExists {
            guard !wasGuest else {
                pendingSwitch = existing
                return
            }
            if await !isLinkedAlready(.google) {
                accountError = String(localized: "That Google account is already used by another Kotek account.")
            }
        } catch {
            accountError = String(localized: "Couldn't link your Google account. Check your connection and try again.")
            log.error("google link failed: \(error.localizedDescription)")
        }
    }

    /// An account whose link was refused as taken. It gets no switch, as a
    /// guest does: its progress is not a guest's to drop, and two are never
    /// merged. But Supabase refuses the same way when it is this very account
    /// that has it, linked on another device — and that is no error.
    private func isLinkedAlready(_ provider: AuthRepository.Provider) async -> Bool {
        try? await refreshProviders()
        return providers.contains(provider)
    }

    /// Ask the server what is linked: it may have been done on another device.
    func refreshProviders() async throws {
        providers = try await auth.fetchProviders()
    }

    /// What they signed in with already had an account, and they chose it over the
    /// guest. No merge: two progress histories for one gangsa cannot be
    /// reconciled sensibly, so this phone's is dropped (it was warned).
    func confirmSwitch(_ existing: AuthRepository.AccountExists) async {
        pendingSwitch = nil
        accountError = nil
        accountBusy = String(localized: "Switching…")
        defer { accountBusy = nil }
        do {
            try await auth.switchAccount(to: existing)
            wipeLocalData()
            setAccount(.signedIn)
            startSync()
            // No name from Apple, which only sends it the first time an Apple
            // ID signs in to the app, and an existing account is by definition
            // not that. Google's comes every time.
            // Back to Settings if that is where it started; anywhere else —
            // the results screen — showed progress that has just been wiped,
            // so carry on into the app instead.
            await didSignIn(fullName: auth.googleName, returnTo: linkOrigin == .settings ? .settings : nil)
        } catch is WebSignIn.Closed {
        } catch {
            // With Apple the guest was signed out first, so a failure here
            // leaves no one signed in. The local data is still here and syncs as a fresh
            // guest the next time anything is saved.
            accountError = String(localized: "Couldn't switch accounts. Check your connection and try again.")
            log.error("account switch failed: \(error.localizedDescription)")
        }
    }

    /// Back to the welcome screen with nothing on the phone.
    func signOut() {
        accountError = nil
        wipeLocalData()
        setAccount(nil)
        Task { [auth] in await auth.signOut() }
        screen = .welcome
    }

    /// Gone for good, from every device: the server deletes the rows and the
    /// user, and revokes Sign in with Apple. Then this phone is wiped the same
    /// way signing out wipes it. A guest's too, with no `code`: what they save
    /// is on the server as well, under an anonymous user.
    func deleteAccount(appleAuthorizationCode code: String?) async {
        accountError = nil
        accountBusy = String(localized: "Deleting account…")
        defer { accountBusy = nil }
        do {
            // A sync still under way must not make a new guest to upload to.
            auth.allowGuests(false)
            // A guest who never got as far as the network has no session, and
            // nothing on the server: the function would only refuse them.
            // An account without one is not that, and is left to be refused.
            if account != .guest || auth.hasSession {
                try await auth.deleteAccount(appleAuthorizationCode: code)
            }
            wipeLocalData()
            setAccount(nil)
            screen = .welcome
        } catch {
            auth.allowGuests(account == .guest)
            accountError = String(localized: "Couldn't delete your account. Check your connection and try again.")
            log.error("account delete failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Save Prompt

    /// Once, ever: a guest who has just set their first record — or played a
    /// few sessions without one — is asked on the results screen whether to
    /// keep it with an Apple ID. The moment the progress is worth something
    /// is the moment losing it would hurt, and also the moment it is most
    /// likely to be heard rather than dismissed.
    func offerSaveIfDue() {
        guard account == .guest,
              !Defaults.bool("hasSeenSavePrompt", false),
              lastSetRecord || profile.sessionsPlayed >= 3
        else { return }
        showingSavePrompt = true
    }

    /// Either answer counts as having asked.
    func dismissSavePrompt() {
        showingSavePrompt = false
        Defaults.set("hasSeenSavePrompt", true)
    }

    // MARK: - Profile

    /// After any sign-in: keep the name that came with it if there is none yet,
    /// then ask for the rest once. `returnTo` nil means carry on into the app.
    ///
    /// The name is saved HERE, before the profile step, because Apple sends it
    /// only on the first sign-in ever — a player who backs out of the step
    /// would otherwise lose it for good.
    private func didSignIn(fullName: String?, returnTo: Route?) async {
        loadPlayer()
        if playerName == nil, let fullName {
            do {
                try await auth.savePlayer(name: fullName, avatar: nil)
                playerName = fullName
            } catch {
                log.error("saving the name failed: \(error.localizedDescription)")
            }
        }
        if playerAvatar == nil {
            openProfileSetup(returnTo: returnTo)
        } else if let returnTo {
            screen = returnTo
        } else {
            begin()
        }
    }

    /// The profile as the account last had it — from the stored session, so
    /// it works offline.
    func loadPlayer() {
        let player = auth.player
        playerName = player.name
        playerAvatar = player.avatar.flatMap(Avatar.init)
        providers = auth.providers
    }

    func openProfileSetup(returnTo: Route?) {
        profileReturn = returnTo
        screen = .profileSetup
    }

    /// Returns whether it saved; the profile step stays up when it did not.
    func savePlayer(name: String, avatar: Avatar) async -> Bool {
        accountError = nil
        accountBusy = "Saving…"
        defer { accountBusy = nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await auth.savePlayer(name: trimmed.isEmpty ? nil : trimmed, avatar: avatar.rawValue)
            if !trimmed.isEmpty { playerName = trimmed }
            playerAvatar = avatar
            return true
        } catch {
            accountError = String(localized: "Couldn't save your profile. Check your connection and try again.")
            log.error("profile save failed: \(error.localizedDescription)")
            return false
        }
    }

    func closeProfileSetup() {
        accountError = nil
        if let profileReturn {
            screen = profileReturn
        } else {
            begin()
        }
    }

    // MARK: - Helpers

    private func setAccount(_ value: Account?) {
        account = value
        auth.allowGuests(value == .guest)
        Defaults.set("account", value?.rawValue ?? "")
    }

    /// Everything that is the player's progress. Onboarding and detection
    /// tuning are left alone: they belong to the phone, not the account.
    private func wipeLocalData() {
        ProfileStore.reset()
        KotekanStore.reset()
        InstrumentPhotoStore.reset()
        NoteClipCapture.deleteAll()
        Self.syncedInstrumentIDs = []
        savedProfiles = []
        profile = ResourceLoader.defaultProfile()
        previousProfile = nil
        kotekans = Kotekan.bundled
        selectedKotekan = nil
        coop = nil
        lastResult = nil
        playerName = nil
        playerAvatar = nil
        providers = []
    }
}
