//
//  GoogleSignInButton.swift
//  Kotek
//
//  Google beside Apple, wherever either is offered: the same capsule and the
//  same size as `AppleSignInButton`, since App Review wants the two as equals,
//  in the white and the colours Google's rules ask for.
//

import SwiftUI

struct GoogleSignInButton: View {
    var title: LocalizedStringKey = "Continue with Google"
    var size = AppButtonSize.regular
    /// As Apple's: "Sign in" is the shorter label, in a narrower button.
    var signIn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image("logo-google")
                    .resizable()
                    .frame(width: size.symbolPoints + 2, height: size.symbolPoints + 2)
                Text(signIn ? "Sign in with Google" : title)
                    .font(.sans(size.labelPoints, weight: .semibold))
                    .foregroundStyle(Theme.ireng)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 12)
            .frame(width: AppleSignInButton.width(size, signIn: signIn), height: size.height)
            .background(.white, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.appPlain)
    }
}
