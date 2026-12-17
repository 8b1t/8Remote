import SwiftUI

// iOS deactivates the scene for system alerts (the first-run Local Network and camera questions), Control
// Center and the app switcher. The connection must survive that and end only in the background.
func check(_ condition: Bool, _ message: String) {
    if !condition { print("FAIL " + message); exit(1) }
}

check(ViewerScenePolicy.keepsConnection(.active, iOS: true), "iOS active keeps the connection")
check(ViewerScenePolicy.keepsConnection(.inactive, iOS: true), "iOS inactive (system alert) keeps the connection")
check(!ViewerScenePolicy.keepsConnection(.background, iOS: true), "iOS background ends the connection")
check(ViewerScenePolicy.keepsConnection(.active, iOS: false), "Mac active keeps the connection")
check(!ViewerScenePolicy.keepsConnection(.inactive, iOS: false), "Mac inactive still ends the connection")
check(!ViewerScenePolicy.keepsConnection(.background, iOS: false), "Mac background ends the connection")
print("ViewerScenePolicy: 6 checks passed")
