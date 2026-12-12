import CoreGraphics

enum StatusItemGeometry {
    static func isUnobstructed(_ button: CGRect, on screen: CGRect, menuBarHeight: CGFloat,
                               topRightArea: CGRect?) -> Bool {
        let menuBar = CGRect(x: screen.minX, y: screen.maxY - menuBarHeight,
                             width: screen.width, height: menuBarHeight)
        let usableArea = topRightArea.map { menuBar.intersection($0) } ?? menuBar
        // AppKit can extend the button frame vertically by two points around the menu bar.
        return !button.isEmpty && !usableArea.isEmpty && usableArea.insetBy(dx: 0, dy: -2).contains(button)
    }

    static func panelTopLeft(size: CGSize, in visibleFrame: CGRect) -> CGPoint {
        let margin: CGFloat = 12
        return CGPoint(x: max(visibleFrame.minX, visibleFrame.maxX - size.width - margin),
                       y: visibleFrame.maxY - margin)
    }
}
