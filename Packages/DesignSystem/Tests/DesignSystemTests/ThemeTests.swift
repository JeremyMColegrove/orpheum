import SwiftUI
import Testing
@testable import DesignSystem

@Test func posterAspectRatioIsTwoByThree() {
    #expect(abs(Theme.posterAspectRatio - 2.0 / 3.0) < 0.0001)
}

/// Sizes adapt to the width, not the platform name: a narrow Mac window is compact.
@Test func layoutFollowsWidth() {
    #if os(tvOS)
    #expect(LayoutClass.forWidth(390) == .tv)
    #else
    #expect(LayoutClass.forWidth(390) == .compact)
    #expect(LayoutClass.forWidth(1440) == .regular)
    #endif
}

/// The type scale from the approved mockups.
@Test func typeScaleMatchesTheMockups() {
    #expect([Metrics.tv, .regular, .compact].map { $0.size(.display) } == [76, 48, 34])
    #expect([Metrics.tv, .regular, .compact].map { $0.size(.body) } == [29, 14, 15])
    #expect(Metrics.tv.focusScale > Metrics.regular.focusScale)
    #expect(Metrics.compact.focusScale == 1)
}

@MainActor @Test func avatarColourIsStableForAName() {
    #expect(Avatar.color(for: "Alex") == Avatar.color(for: "Alex"))
}

@MainActor @Test func qrCodeRenders() throws {
    let image = try #require(QRCodeView.makeImage("https://example.com/link/?pin=9S9N"))
    #expect(image.width >= 21)
    #expect(image.width == image.height)
}
