import CoreGraphics
@testable import PasteMacCore
import Testing

/// The more menu sits at the screen's trailing edge. It must open leftward so that it never
/// crosses onto an adjacent display, where macOS moves it off-screen and closes it.
private let anchor = CGRect(x: 1880, y: 40, width: 28, height: 28)
private let menu = CGSize(width: 185, height: 206)

@MainActor @Test(arguments: [false, true])
func trailingMenuOpensBelowAnchorWithAlignedTrailingEdges(isFlipped: Bool) {
    let origin = TrailingMenuAnchor.menuOrigin(anchor: anchor, menuSize: menu,
                                               isFlipped: isFlipped, spaceBelow: menu.height)

    #expect(origin.x + menu.width == anchor.maxX)
    // The menu's top edge meets the anchor's bottom edge.
    #expect(origin.y == (isFlipped ? anchor.maxY : anchor.minY))
}

@MainActor @Test(arguments: [false, true])
func trailingMenuOpensAboveAnchorWhenTheScreenEndsBelowIt(isFlipped: Bool) {
    let origin = TrailingMenuAnchor.menuOrigin(anchor: anchor, menuSize: menu,
                                               isFlipped: isFlipped, spaceBelow: menu.height - 1)

    #expect(origin.x + menu.width == anchor.maxX)
    // The menu's bottom edge meets the anchor's top edge.
    if isFlipped {
        #expect(origin.y + menu.height == anchor.minY)
    } else {
        #expect(origin.y - menu.height == anchor.maxY)
    }
}
