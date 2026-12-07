import SwiftUI

/// A titled, horizontally scrolling row of cards (Home rows, cast, extras, episodes). The row
/// starts at the screen margin and scrolls to the edge; on TV it is one focus section.
public struct Shelf<Data: RandomAccessCollection, ID: Hashable, Card: View>: View {
    let title: String?
    let data: Data
    let id: KeyPath<Data.Element, ID>
    let cardWidth: CGFloat?
    let card: (Data.Element) -> Card
    @Environment(\.metrics) private var metrics

    /// - Parameter cardWidth: fixes each card's width (posters, stills); nil lets cards size themselves.
    public init(_ title: String?, data: Data, id: KeyPath<Data.Element, ID>, cardWidth: CGFloat?,
                @ViewBuilder card: @escaping (Data.Element) -> Card) {
        self.title = title
        self.data = data
        self.id = id
        self.cardWidth = cardWidth
        self.card = card
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: metrics.rowTitleSize * 0.55) {
            if let title {
                SectionTitle(title).padding(.horizontal, metrics.screenMargin)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: metrics.cardSpacing) {
                    ForEach(data, id: id) { element in
                        card(element).frame(width: cardWidth)
                    }
                }
                .padding(.horizontal, metrics.screenMargin)
                // Room for the focused card's lift and ring.
                .padding(.vertical, metrics.isTV ? 24 : 8)
            }
            .scrollClipDisabled()
            .focusGroup()
        }
    }
}

public extension Shelf where Data.Element: Identifiable, ID == Data.Element.ID {
    init(_ title: String?, data: Data, cardWidth: CGFloat?, @ViewBuilder card: @escaping (Data.Element) -> Card) {
        self.init(title, data: data, id: \.id, cardWidth: cardWidth, card: card)
    }
}

/// A row or section heading.
public struct SectionTitle: View {
    let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        Text(text)
            .textRole(.rowTitle)
            .foregroundStyle(Palette.text)
            .accessibilityAddTraits(.isHeader)
    }
}
