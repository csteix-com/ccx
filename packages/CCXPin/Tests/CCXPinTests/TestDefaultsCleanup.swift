import CoreFoundation
import Darwin
import Foundation

func cleanupIsolatedUserDefaults(_ defaults: UserDefaults, suiteName: String) {
    defaults.removePersistentDomain(forName: suiteName)
    CFPreferencesAppSynchronize(suiteName as CFString)
    guard suiteName.hasPrefix("com.lizhichaox.ccx.tests."),
          !suiteName.contains("/"),
          !suiteName.contains("..")
    else { return }
    if let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
        let plistURL = libraryURL
            .appendingPathComponent("Preferences", isDirectory: true)
            .appendingPathComponent("\(suiteName).plist")
        var st = stat()
        if Darwin.lstat(plistURL.path, &st) == 0,
           (st.st_mode & S_IFMT) == S_IFREG,
           st.st_uid == Darwin.getuid() {
            _ = Darwin.unlink(plistURL.path)
        }
    }
}
