/// An array's elements with their positions, for a `ForEach` that needs both: a view over the
/// array, not a copy, so a long list isn't rebuilt each time it changes.
struct Indexed<Element>: RandomAccessCollection {
    struct Row {
        let index: Int
        let element: Element
    }

    let base: [Element]

    init(_ base: [Element]) {
        self.base = base
    }

    var startIndex: Int { base.startIndex }
    var endIndex: Int { base.endIndex }
    subscript(position: Int) -> Row { Row(index: position, element: base[position]) }
}
