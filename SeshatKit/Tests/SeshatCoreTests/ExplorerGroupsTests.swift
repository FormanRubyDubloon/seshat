import Testing
@testable import SeshatCore

/// The Explorer's group list kept swapping groups with the same number of metrics each time it was
/// drawn: a dictionary's order differs from one copy to the next.
@Test func explorerGroupsKeepTheirOrder() {
    let counts = ["Nutrition": 34, "Activity": 21, "Heart": 9, "Mobility": 8, "Body": 5, "Hearing": 5, "Sleep": 2,
                  "Respiratory": 2, "Mindfulness": 2, "Vitals": 1, "Other": 1]
    var n: Int64 = 0
    let items = counts.flatMap { g, c in
        (0..<c).map { _ -> MeasureListItem in
            n += 1
            return MeasureListItem(id: n, identifier: "x\(n)", name: "m\(n)", group: g, kind: .reading, unit: "", recordCount: 1, sourceCount: 1)
        }
    }
    let want = ["Nutrition", "Activity", "Heart", "Mobility", "Body", "Hearing", "Mindfulness", "Respiratory", "Sleep", "Other", "Vitals"]
    // Built many times, each from a dictionary at a new address, as each redraw does.
    var kept: [[(name: String, count: Int)]] = []
    for _ in 0..<50 { kept.append(MeasureListItem.groups(items.shuffled())) }
    #expect(kept.allSatisfy { $0.map(\.name) == want })
}
