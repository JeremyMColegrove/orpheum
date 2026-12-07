import DesignSystem
import SwiftUI

extension View {
    /// Apple TV: pictures and rows run under the TV's side and bottom overscan margins (the
    /// system's 80 pt sides otherwise show as black bars). Text and focusable content keep
    /// `metrics.screenMargin` (90 pt) from the screen edge, which is overscan-safe. Applied inside
    /// the navigation stack too: its pages get the safe area again from the system.
    @ViewBuilder
    func edgeToEdgeOnTV() -> some View {
        #if os(tvOS)
        ignoresSafeArea(.container, edges: [.horizontal, .bottom])
        #else
        self
        #endif
    }

    /// A tab's first page runs full-bleed with no system bar; pushed pages
    /// show the system's bar and back button (`systemBackButton()`); Apple TV uses the remote's
    /// Back button. Mac: the window toolbar stays but shows nothing (no title, no
    /// background, no system back button). Hiding it took the close, minimize and full-screen
    /// buttons with it (keep them).
    @ViewBuilder
    func hidesNavigationChrome(_ hidden: Bool = true) -> some View {
        #if os(macOS)
        toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .navigationBarBackButtonHidden(hidden)
        #else
        toolbarVisibility(hidden ? .hidden : .automatic, for: .navigationBar)
        #endif
    }

    /// Every pushed page: the system's navigation bar and back button, so the system's back
    /// gestures work on every device (iPhone/iPad edge swipe, Mac trackpad and ⌘[). The bar floats over the page, which keeps the same room at the top.
    /// Apple TV: no bar; the remote's Back button.
    /// `systemBackButton()` on a pushed page; nothing on a tab's first page.
    @ViewBuilder
    func backButton(_ pushed: Bool) -> some View {
        if pushed { systemBackButton() } else { self }
    }

    @ViewBuilder
    func systemBackButton() -> some View {
        #if os(tvOS)
        hidesNavigationChrome()
        #else
        environment(\.pageTopInset, PlatformActions.backButtonClearance)
            #if os(iOS)
            // `.automatic` isn't enough: the tab's first page hid the bar, and that sticks.
            .toolbarVisibility(.visible, for: .navigationBar)
            #endif
        #endif
    }

    /// Mac: measure from the window's top edge, not below the strip the window keeps for its
    /// (hidden) toolbar. Every top row uses it, so the tab bar, back buttons and the player's
    /// title row all sit at the same height.
    @ViewBuilder
    func macWindowTop() -> some View {
        #if os(macOS)
        ignoresSafeArea(.container, edges: .top)
        #else
        self
        #endif
    }
}

extension PlatformActions {
    /// Where every top row starts (tab bar, back button, the player's title row).
    static var topRowInset: CGFloat {
        #if os(macOS)
        10 + windowTopInset
        #else
        4
        #endif
    }

    /// Height of a top row's content (the tab bar's pills and glass buttons).
    static let topRowHeight: CGFloat = 40

    /// A top row with its spacing above and below. Mac: a little room under the solid toolbar.
    static var topBarHeight: CGFloat {
        #if os(macOS)
        8
        #else
        topRowInset + topRowHeight + 14
        #endif
    }

    /// How far a pushed page's own header starts below the top, to clear the back button.
    static var backButtonClearance: CGFloat { topBarHeight }
}
