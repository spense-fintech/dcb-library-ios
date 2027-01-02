import XCTest
@testable import dcb_library_ios

final class JailbreakCheckTests: XCTestCase {

    private func signals(files: Set<String> = [], libraries: [String] = []) -> [String] {
        JailbreakCheck(fileExists: { files.contains($0) }, loadedLibraries: { libraries }).signals()
    }

    func testAnUntouchedPhoneHasNoSigns() {
        let own = ["/usr/lib/libobjc.A.dylib", "/System/Library/Frameworks/UIKit.framework/UIKit",
                   "/private/var/containers/Bundle/Application/x/Bank.app/Frameworks/Partner.framework/Partner"]
        XCTAssertEqual(signals(libraries: own), [])
    }

    func testAJailbreakFileIsReported() {
        XCTAssertEqual(signals(files: ["/Applications/Cydia.app"]), ["files"])
        XCTAssertEqual(signals(files: ["/var/jb/usr/bin"]), ["files"])
    }

    func testAnInjectedLibraryIsReported() {
        XCTAssertEqual(signals(libraries: ["/var/jb/usr/lib/libellekit.dylib"]), ["libraries"])
        XCTAssertEqual(signals(libraries: ["/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"]), ["libraries"])
    }

    func testBothAreReported() {
        XCTAssertEqual(signals(files: ["/etc/apt"], libraries: ["/x/FridaGadget.dylib"]), ["files", "libraries"])
    }

    /// The real reads run: this process has libraries loaded, and none of them is a sign.
    func testReadsTheRealProcess() {
        XCTAssertFalse(JailbreakCheck().loadedLibraries().isEmpty)
        XCTAssertFalse(JailbreakCheck(fileExists: { _ in false }).signals().contains("libraries"))
    }
}
