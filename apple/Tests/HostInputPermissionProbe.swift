import Foundation

// The Host names the list that holds the remote-input permission for each macOS version and, from 27.3,
// tells the user to add the app by hand, because the request shows no prompt there.
func check(_ condition: Bool, _ message: String) {
    if !condition { print("FAIL " + message); exit(1) }
}
func v(_ major: Int, _ minor: Int, _ patch: Int = 0) -> OperatingSystemVersion {
    OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
}

check(HostInputPermission.listName(v(15, 6, 1)) == "Accessibility", "macOS 15 uses Accessibility")
check(HostInputPermission.listName(v(26, 7, 4)) == "Accessibility", "macOS 26 uses Accessibility")
check(HostInputPermission.listName(v(27, 0)) == "Device Control and Data Access", "27.0 renamed the list")
check(HostInputPermission.listName(v(27, 2, 1)) == "Device Control and Data Access", "27.2.1 keeps the 27.0 name")
check(HostInputPermission.listName(v(27, 3)) == "System & App Protection Override", "27.3 moved control to the override list")
check(HostInputPermission.listName(v(28, 0)) == "System & App Protection Override", "later versions keep the override list")
check(HostInputPermission.settingsPane(v(15, 6, 1)) == "Privacy_Accessibility", "macOS 15 opens the Accessibility list")
check(HostInputPermission.settingsPane(v(27, 2)) == "Privacy_Accessibility", "27.2 opens the renamed list")
check(HostInputPermission.settingsPane(v(27, 3)) == nil, "27.3 opens Privacy & Security itself")
let manual = HostInputPermission.guidance(v(27, 3))
check(manual.contains("System & App Protection Override") && manual.contains("+"), "27.3 guidance names the list and the + button")
check(HostInputPermission.guidance(v(15, 6, 1)) == "Required for remote input.", "macOS 15 guidance is unchanged")
print("HostInputPermission: 11 checks passed")
