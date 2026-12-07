import SwiftUI

// Pages made of rows (a playlist, an album, the Songs page, Add Songs) are one system list
//: the system keeps focus when rows come and go (Apple TV), swiping and
// reordering (iPhone, iPad), and scrolling. Our rows keep their own look on top of it.

extension View {
    /// A row of one of these lists: no separator or system background, `inset` at each side.
    func plainListRow(inset: CGFloat) -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: inset, bottom: 0, trailing: inset))
            .listRowBackground(Color.clear)
            #if !os(tvOS)
            .listRowSeparator(.hidden)
            #endif
    }

    /// The list itself: plain, on the page's own background, rows as tall as their content, and
    /// `topMargin` above the first row.
    func pageList(topMargin: CGFloat = 0) -> some View {
        listStyle(.plain)
            #if !os(tvOS)
            .scrollContentBackground(.hidden)
            #endif
            .environment(\.defaultMinListRowHeight, 0)
            .contentMargins(.top, topMargin, for: .scrollContent)
            .scrollIndicators(.hidden)
    }
}
