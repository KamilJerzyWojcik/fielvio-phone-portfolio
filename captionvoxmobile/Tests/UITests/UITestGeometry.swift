import XCTest
import UIKit

/// XCTest reports fractional points after view transforms. This tolerance only
/// covers floating-point arithmetic, far below one physical screen pixel.
enum UITestGeometry {
    static let epsilon: CGFloat = 0.000001
    static let minimumHitHeight: CGFloat = 44

    static func contains(_ frame: CGRect, in viewport: CGRect) -> Bool {
        viewport.insetBy(dx: -epsilon, dy: -epsilon).contains(frame)
    }

    static func hasMinimumHitHeight(_ height: CGFloat) -> Bool {
        height.isFinite && height + epsilon >= minimumHitHeight
    }
}

extension XCTestCase {
    func assertMinimumHitHeight(_ element: XCUIElement, message: String = "",
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(UITestGeometry.hasMinimumHitHeight(element.frame.height),
                      "Expected at least 44 pt; measured \(element.frame.height). \(message)", file: file, line: line)
    }
}

final class UITestGeometryTests: XCTestCase {
    func testCaptured44PointHeightPassesWithoutAcceptingUndersizedTargets() {
        XCTAssertTrue(UITestGeometry.hasMinimumHitHeight(43.999999999999886))
        XCTAssertTrue(UITestGeometry.hasMinimumHitHeight(44))
        XCTAssertFalse(UITestGeometry.hasMinimumHitHeight(43.999))
        XCTAssertFalse(UITestGeometry.hasMinimumHitHeight(43.5))
        XCTAssertFalse(UITestGeometry.hasMinimumHitHeight(.infinity))
        XCTAssertFalse(UITestGeometry.hasMinimumHitHeight(.nan))
    }

    func testCapturedEqualViewportBoundsIgnoreOnlyArithmeticRounding() {
        let viewport = CGRect(x: 13.666666666666666, y: 117.66666666666667, width: 375, height: 667)
        let measured = CGRect(x: 13.666666666666666, y: 117.66666666666663, width: 375, height: 667)
        XCTAssertFalse(viewport.contains(measured))
        XCTAssertTrue(UITestGeometry.contains(measured, in: viewport))
    }

    func testMeaningfulOverflowRemainsOutsideTheViewportOnEveryEdge() {
        let viewport = CGRect(x: 20, y: 30, width: 375, height: 667)
        for displacement in [CGVector(dx: -0.001, dy: 0), CGVector(dx: 0.001, dy: 0),
                             CGVector(dx: 0, dy: -0.001), CGVector(dx: 0, dy: 0.001)] {
            XCTAssertFalse(UITestGeometry.contains(viewport.offsetBy(dx: displacement.dx, dy: displacement.dy), in: viewport))
        }
        XCTAssertFalse(UITestGeometry.contains(viewport.offsetBy(dx: 0, dy: 44), in: viewport))
    }
}
