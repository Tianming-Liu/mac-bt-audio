import CoreGraphics
import Testing
@testable import MacBTAudioApp

@Test func notchAndScreenEdgesCannotAnchorPopover() {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let rightOfNotch = CGRect(x: 832, y: 944, width: 680, height: 38)

    func canAnchor(x: CGFloat, width: CGFloat = 28) -> Bool {
        StatusItemGeometry.isUnobstructed(CGRect(x: x, y: 944, width: width, height: 38), on: screen,
                                           menuBarHeight: 38, topRightArea: rightOfNotch)
    }

    #expect(canAnchor(x: 832))
    #expect(!canAnchor(x: 820))
    #expect(!canAnchor(x: 680))
    #expect(!canAnchor(x: 1500))
    #expect(!canAnchor(x: 900, width: 0))
}

@Test func regularMenuBarUsesTheScreenOriginAndTopEdge() {
    let screen = CGRect(x: -1920, y: 100, width: 1920, height: 1080)
    let button = CGRect(x: -48, y: 1156, width: 24, height: 24)

    #expect(StatusItemGeometry.isUnobstructed(button, on: screen, menuBarHeight: 24, topRightArea: nil))
    #expect(StatusItemGeometry.isUnobstructed(button.insetBy(dx: 0, dy: -2), on: screen,
                                             menuBarHeight: 24, topRightArea: nil))
    #expect(!StatusItemGeometry.isUnobstructed(button.offsetBy(dx: 0, dy: -30), on: screen,
                                              menuBarHeight: 24, topRightArea: nil))
}

@Test func fallbackPanelIsInsetFromVisibleScreenCorner() {
    let visible = CGRect(x: -1480, y: 65, width: 1480, height: 850)
    let size = CGSize(width: 410, height: 500)

    #expect(StatusItemGeometry.panelTopLeft(size: size, in: visible) == CGPoint(x: -422, y: 903))
}
