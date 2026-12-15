import Foundation

/// Integration tests run the helper unprivileged with `RUFETCH_TEST_MODE=1`, which skips the
/// peer check and allows disk-image targets. The variable is ignored when running as root, so
/// it can never weaken the real, admin-launched helper.
public enum TestMode {
    public static func isEnabled(euid: uid_t, environment: [String: String]) -> Bool {
        euid != 0 && environment["RUFETCH_TEST_MODE"] == "1"
    }
}
