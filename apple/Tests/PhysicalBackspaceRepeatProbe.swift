var repeatState = PhysicalBackspaceRepeat()
precondition(repeatState.begin(at: 10, plain: true))
precondition(!repeatState.begin(at: 10.01, plain: true)) // duplicate first / OS repeat
precondition(!repeatState.tick(at: 10.44))
precondition(repeatState.tick(at: 10.45))
precondition(!repeatState.tick(at: 10.45))
precondition(repeatState.tick(at: 100)) // stalled run loop emits once
precondition(!repeatState.tick(at: 100.001)) // no catch-up
repeatState.cancel()
precondition(!repeatState.tick(at: 200)) // queued callback after key-up
precondition(repeatState.begin(at: 201, plain: false)) // chord sends first down
precondition(!repeatState.tick(at: 202)) // but no repeating shortcut
repeatState.cancel()
precondition(repeatState.begin(at: 203, plain: true))
repeatState.suppress() // modifier / other key introduced mid-hold
precondition(!repeatState.tick(at: 204))
precondition(!repeatState.begin(at: 205, plain: true)) // no restart before physical up
repeatState.cancel()
precondition(repeatState.begin(at: 206, plain: true))
precondition(repeatState.tick(at: 206.45))
print("Physical Backspace repeat scheduling passed")
