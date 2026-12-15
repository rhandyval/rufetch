import CBzip2
import CZlib
import Testing
@testable import RufEtchCore

@Test func systemLibrariesLink() {
    #expect(String(cString: zlibVersion()).hasPrefix("1."))
    #expect(String(cString: BZ2_bzlibVersion()).hasPrefix("1."))
    #expect(RufEtchCore.version == "0.1.0")
}
