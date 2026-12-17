import AppKit
import SwiftUI

/// Opens an AppKit menu below its anchor with the two trailing edges aligned.
///
/// SwiftUI's `Menu` opens rightward from its button. The panel's more button sits at the
/// screen's trailing edge, so that menu crosses onto an adjacent display, and macOS then
/// moves it off every screen and closes it. Aligning the trailing edges keeps the whole menu
/// on the screen that shows the panel. The menu opens upward only when the space below the
/// anchor on that screen is too short for it.
@MainActor
final class TrailingMenuAnchor {
    fileprivate weak var view: NSView?

    func popUp(_ menu: NSMenu) {
        guard let view, let window = view.window else { return }
        let anchorOnScreen = window.convertToScreen(view.convert(view.bounds, to: nil))
        let spaceBelow = window.screen.map { anchorOnScreen.minY - $0.visibleFrame.minY } ?? .infinity
        let origin = Self.menuOrigin(anchor: view.bounds, menuSize: menu.size,
                                     isFlipped: view.isFlipped, spaceBelow: spaceBelow)
        menu.popUp(positioning: nil, at: origin, in: view)
    }

    /// The menu's top-left corner in the anchor's coordinates. `menuSize` is `NSMenu.size`,
    /// the visible menu without the shadow margins of its window.
    static func menuOrigin(anchor: CGRect, menuSize: CGSize, isFlipped: Bool, spaceBelow: CGFloat) -> CGPoint {
        let opensDown = menuSize.height <= spaceBelow
        let top: CGFloat = switch (opensDown, isFlipped) {
        case (true, false): anchor.minY
        case (true, true): anchor.maxY
        case (false, false): anchor.maxY + menuSize.height
        case (false, true): anchor.minY - menuSize.height
        }
        return CGPoint(x: anchor.maxX - menuSize.width, y: top)
    }
}

struct TrailingMenuAnchorView: NSViewRepresentable {
    let anchor: TrailingMenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}
