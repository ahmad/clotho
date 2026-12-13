import UIKit
import XCTest

extension XCTestCase {
    /// Attaches the whole screen, upright. `app.screenshot()` comes out portrait and cropped when the iPad is in
    /// landscape, and `XCUIScreen.main.screenshot()` whole but still in the panel's portrait: this one turns it
    /// to the way the device is held.
    func attachScreen(_ name: String) {
        let shot = XCTAttachment(image: Self.upright(XCUIScreen.main.screenshot().image, held: XCUIDevice.shared.orientation))
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Chooses Light, Dark or System in Settings, which must be showing. The picker is scrolled to first, until
    /// it is clear of the navigation bar and the tab bar: Settings has a row for every machine above it, so it
    /// can start out of the list or under the tab bar, where a tap lands on a tab instead.
    func chooseAppearance(_ app: XCUIApplication, _ appearance: String) {
        let picker = app.buttons["appearancePicker"]
        let tabBar = app.tabBars.firstMatch
        let bottom = tabBar.exists ? tabBar.frame.minY : app.windows.firstMatch.frame.maxY
        // The navigation bar's height changes as the list scrolls (its large title folds): asked each time.
        let clear = {
            picker.exists && picker.isHittable && picker.frame.minY >= app.navigationBars.firstMatch.frame.maxY
                && picker.frame.maxY <= bottom
        }
        // Settings may still be coming in: a row that isn't there yet is not one to scroll for.
        _ = picker.waitForExistence(timeout: 3)
        for _ in 0..<6 where !clear() { app.swipeUp() }
        for _ in 0..<12 where !clear() { app.swipeDown() }
        XCTAssertTrue(clear(), "the Appearance picker isn't on screen in Settings")
        picker.tap()
        app.buttons[appearance].tapWhenSettled()
        sleep(1)
    }

    /// `image` (the panel as it is in portrait) turned for a device held in landscape; unchanged otherwise.
    static func upright(_ image: UIImage, held orientation: UIDeviceOrientation) -> UIImage {
        guard orientation.isLandscape, let pixels = image.cgImage else { return image }
        let turned = UIImage(cgImage: pixels, scale: image.scale, orientation: orientation == .landscapeLeft ? .left : .right)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        // Drawn, so the turn is in the pixels: a PNG carries no orientation.
        return UIGraphicsImageRenderer(size: turned.size, format: format).image { _ in
            turned.draw(in: CGRect(origin: .zero, size: turned.size))
        }
    }
}
