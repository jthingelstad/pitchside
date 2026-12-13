import XCTest

/// The Throwing Wood section and the account screen, against the Debug build's demo
/// account (`DemoThrowingWood`): no test reaches the network or signs in to production.
@MainActor
final class ThrowingWoodTests: XCTestCase {
  let app = XCUIApplication()

  override func setUp() { continueAfterFailure = false }

  func launch(signedIn: Bool) {
    app.launchArguments = ["-PitchsideDemo", "-PitchsideScreen", "throwingwood"]
    if signedIn { app.launchArguments.append("-PitchsideTWSignedIn") }
    app.launch()
  }

  func element(_ id: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
    let found = app.descendants(matching: .any).matching(identifier: id).firstMatch
    XCTAssertTrue(found.waitForExistence(timeout: 5), "Missing \(id)\n\(app.debugDescription)", file: file, line: line)
    return found
  }

  func text(_ words: String, file: StaticString = #filePath, line: UInt = #line) {
    let found = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
    XCTAssertTrue(found.waitForExistence(timeout: 5), "Missing text \(words)\n\(app.debugDescription)", file: file, line: line)
  }

  func shot(_ name: String) {
    Thread.sleep(forTimeInterval: 0.5)
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  func testSignInWithACodeThenSignOut() {
    launch(signedIn: false)
    shot("ThrowingWood-signed-out")
    element("throwingWoodSignIn").tap()
    let email = element("accountEmail")
    email.tap()
    email.typeText("player@example.com")
    shot("Account-email")
    element("sendCode").tap()
    text("We sent a code to player@example.com")
    let code = element("accountCode")
    code.tap()
    code.typeText("000000")
    element("verifyCode").tap()
    text("That code is not right")
    code.tap()
    code.typeText(XCUIKeyboardKey.delete.rawValue.repeated(6) + "123456")
    element("verifyCode").tap()
    XCTAssertTrue(element("accountCard").exists)
    text("#K7QM3RXT")
    shot("Account-signed-in")
    element("signOut").tap()
    XCTAssertTrue(element("accountEmail").exists)
  }

  func testGamesOpenAsReadOnlySheets() {
    launch(signedIn: true)
    XCTAssertTrue(element("tw-AAAA2222").exists)
    text("Lantern Hollow")
    text("Backyard")
    // Over a year old and a watched game have no sheet, and say why.
    text("Over a year old")
    text("No score sheet for this game")
    shot("ThrowingWood-games")
    element("tw-AAAA2222").tap()
    XCTAssertTrue(app.staticTexts["Score sheet"].waitForExistence(timeout: 8), app.debugDescription)
    shot("ThrowingWood-sheet")
    // A game whose sheet the api does not have says so after a tap, and stays put.
    app.buttons["Back to Throwing Wood"].tap()
    element("tw-CCCC4444").tap()
    let row = element("tw-CCCC4444")
    let said = NSPredicate(format: "label CONTAINS 'No score sheet for this game'")
    XCTAssertEqual(
      XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: said, object: row)], timeout: 5), .completed,
      app.debugDescription)
    XCTAssertFalse(app.staticTexts["Score sheet"].exists)
  }
}

extension String {
  fileprivate func repeated(_ n: Int) -> String { String(repeating: self, count: n) }
}
