import SwiftUI
import SeshatCore

/// Edit Layout: handles on a tile's sides, bottom and bottom corners. Dragging one resizes the
/// tile a whole column or row at a time, so its size always snaps to the grid, and the other
/// tiles make room as it grows. The size is saved when the drag ends.
///
/// Both sides change the width. Tiles flow from the board's top left, so a tile keeps its place
/// in the order and grows to the right, whichever side is dragged.
struct TileResizeHandles: ViewModifier {
    var dash: DashboardModel
    var tile: Tile

    func body(content: Content) -> some View {
        content.overlay {
            if dash.editing {
                GeometryReader { geo in
                    ForEach(ResizeHandle.Edge.allCases, id: \.self) { edge in
                        ResizeHandle(dash: dash, tile: tile, edge: edge, size: geo.size)
                    }
                }
            }
        }
    }
}

private struct ResizeHandle: View {
    enum Edge: CaseIterable { case leading, trailing, bottom, bottomLeading, bottomTrailing }

    var dash: DashboardModel
    var tile: Tile
    var edge: Edge
    /// The tile's size on screen.
    var size: CGSize

    /// The tile's size and one column's step when the drag began.
    @State private var start: (width: Int, height: Int, columnStep: CGFloat)?
    @State private var hovering = false

    private static let gap = Theme.tileGap
    private static let rowStep = Theme.tileRowHeight + Theme.tileGap
    /// How far the hit area reaches across the edge, half of it into the gap.
    private static let reach: CGFloat = 14

    private var changesWidth: Bool { edge != .bottom }
    private var changesHeight: Bool { edge == .bottom || edge == .bottomLeading || edge == .bottomTrailing }
    /// Dragging a left handle to the left grows the tile.
    private var widthSign: CGFloat { edge == .leading || edge == .bottomLeading ? -1 : 1 }

    var body: some View {
        let active = hovering || start != nil
        ZStack {
            Color.clear.contentShape(Rectangle())
            grip.opacity(active ? 1 : 0.55)
        }
        .frame(width: hitSize.width, height: hitSize.height)
        .position(center)
        .onHover { hovering = $0 }
        .pointerStyle(.frameResize(position: pointerPosition))
        .gesture(drag)
        .help("Drag to resize")
        .accessibilityHidden(true)
    }

    @ViewBuilder private var grip: some View {
        switch edge {
        case .leading, .trailing:
            Capsule().fill(Theme.accent).frame(width: 5, height: min(36, size.height / 3))
        case .bottom:
            Capsule().fill(Theme.accent).frame(width: min(36, size.width / 3), height: 5)
        case .bottomLeading, .bottomTrailing:
            Circle().fill(Theme.accent).frame(width: 9, height: 9)
        }
    }

    private var hitSize: CGSize {
        let r = Self.reach, corner: CGFloat = 22
        switch edge {
        case .leading, .trailing: return CGSize(width: r, height: max(0, size.height - corner * 2))
        case .bottom: return CGSize(width: max(0, size.width - corner * 2), height: r)
        case .bottomLeading, .bottomTrailing: return CGSize(width: corner, height: corner)
        }
    }

    private var center: CGPoint {
        switch edge {
        case .leading: CGPoint(x: 0, y: size.height / 2)
        case .trailing: CGPoint(x: size.width, y: size.height / 2)
        case .bottom: CGPoint(x: size.width / 2, y: size.height)
        case .bottomLeading: CGPoint(x: 0, y: size.height)
        case .bottomTrailing: CGPoint(x: size.width, y: size.height)
        }
    }

    private var pointerPosition: FrameResizePosition {
        switch edge {
        case .leading: .leading
        case .trailing: .trailing
        case .bottom: .bottom
        case .bottomLeading: .bottomLeading
        case .bottomTrailing: .bottomTrailing
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                let s = start ?? {
                    let w = CGFloat(max(1, tile.width))
                    let column = (size.width - (w - 1) * Self.gap) / w
                    let begun = (tile.width, tile.height, column + Self.gap)
                    start = begun
                    return begun
                }()
                let (w, h) = snapped(from: s, by: value.translation)
                if w != tile.width || h != tile.height {
                    withAnimation(.snappy(duration: 0.2)) {
                        dash.setSize(tile.id, width: w, height: h, save: false)
                    }
                }
            }
            .onEnded { value in
                guard let s = start else { return }
                let (w, h) = snapped(from: s, by: value.translation)
                start = nil
                dash.setSize(tile.id, width: w, height: h, save: true)
            }
    }

    /// The size the drag has reached, in whole columns and rows. A column or row is taken once
    /// the edge is past its middle.
    private func snapped(from s: (width: Int, height: Int, columnStep: CGFloat), by t: CGSize) -> (Int, Int) {
        let w = changesWidth ? s.width + Int((widthSign * t.width / s.columnStep).rounded()) : s.width
        let h = changesHeight ? s.height + Int((t.height / Self.rowStep).rounded()) : s.height
        return (min(max(1, w), Tile.maxWidth), min(max(1, h), Tile.maxHeight))
    }
}
