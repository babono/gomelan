//
//  WebSignIn.swift
//  Kotek
//
//  The web page Google signs in on, over the app. No Google SDK: Supabase
//  gives the address, and the page ends by sending one back to ours, which
//  the session catches itself — it never reaches `onOpenURL`, where shared
//  kotekan arrive.
//

import AuthenticationServices
import UIKit

final class WebSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    /// The player closed the page: a choice, not an error.
    struct Closed: Error {}

    /// Held until the page is done: the session keeps only a weak hold on us.
    private var session: ASWebAuthenticationSession?

    /// Show `page`, and hand back the address it ended on.
    static func open(_ page: URL, returningTo scheme: String) async throws -> URL {
        let web = WebSignIn()
        defer { web.session = nil }
        do {
            return try await withCheckedThrowingContinuation { continuation in
                // `@Sendable`, so it is not tied to the main actor: nothing
                // promises which thread the answer comes on.
                let session = ASWebAuthenticationSession(
                    url: page,
                    callback: .customScheme(scheme)
                ) { @Sendable url, error in
                    if let url {
                        continuation.resume(returning: url)
                    } else {
                        continuation.resume(throwing: error ?? Closed())
                    }
                }
                session.presentationContextProvider = web
                web.session = session
                session.start()
            }
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            throw Closed()
        }
    }

    func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
        .current
    }
}

extension ASPresentationAnchor {
    /// The window to put a sign-in sheet over.
    static var current: ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let key = scenes.flatMap(\.windows).first(where: \.isKeyWindow) { return key }
        // Only reachable with no key window, which a tap rules out.
        return ASPresentationAnchor(windowScene: scenes[0])
    }
}
