import Foundation
import Testing

/// The app keeps its hands off the first-run folder panel, the widgets and
/// iCloud Drive while it hosts the unit tests, and it tells that it does by
/// looking for XCTest's classes (`NSClassFromString("XCTestCase")` in
/// ContentView, ScanLibrary and ScannerEngine). These tests are Swift
/// Testing ones, so this checks that the runner still loads XCTest into the
/// host: if a later Xcode stops doing so, those guards go quiet.
struct TestHostTests {
    @Test func theHostCanTellItIsRunningTests() {
        #expect(NSClassFromString("XCTestCase") != nil)
    }
}
