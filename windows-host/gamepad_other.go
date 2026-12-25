//go:build !windows

package main

type ViGEmGamepad struct{}

func OpenViGEmGamepad() *ViGEmGamepad  { return &ViGEmGamepad{} }
func (g *ViGEmGamepad) Ready() bool    { return false }
func (g *ViGEmGamepad) Apply(GamepadState) error { return nil }
func (g *ViGEmGamepad) ReleaseAll()    {}
func (g *ViGEmGamepad) Close()         {}
