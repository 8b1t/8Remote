package main

import (
	"encoding/json"
	"os"
	"path/filepath"
)

// HostPreferences holds non-secret GUI preferences only.
// Credentials, pairing keys, invites, and AllowInput are never stored here.
type HostPreferences struct {
	Reusable    bool   `json:"reusable"`
	KeepAwake   bool   `json:"keepAwake"`
	AllowPublic bool   `json:"allowPublic,omitempty"`
	PublicHost  string `json:"publicHost,omitempty"`
	UDPPort     int    `json:"udpPort,omitempty"`
	Quality     string `json:"quality,omitempty"`
	FPS         int    `json:"fps,omitempty"`
	Codec       string `json:"codec,omitempty"`
	LowPing      bool   `json:"lowPing,omitempty"`
	BitrateMbps  int    `json:"bitrateMbps,omitempty"`
	DisplayIndex int    `json:"displayIndex,omitempty"`
	MatchDisplay bool   `json:"matchDisplay,omitempty"`
}

func hostPreferencesPath() string {
	base := os.Getenv("LOCALAPPDATA")
	if base == "" {
		dir, err := os.UserConfigDir()
		if err != nil || dir == "" {
			return ""
		}
		base = dir
	}
	return filepath.Join(base, "8Remote", "preferences.json")
}

func LoadHostPreferences() HostPreferences {
	p := HostPreferences{}
	path := hostPreferencesPath()
	if path == "" {
		return p
	}
	data, err := os.ReadFile(path)
	if err != nil || len(data) == 0 || len(data) > 4096 {
		return p
	}
	var loaded HostPreferences
	if err := json.Unmarshal(data, &loaded); err != nil {
		return p
	}
	if loaded.PublicHost != "" {
		if norm, ok := normalizePublicHost(loaded.PublicHost); ok {
			loaded.PublicHost = norm
		} else {
			loaded.PublicHost = ""
		}
	}
	if loaded.UDPPort < 0 || loaded.UDPPort > 65535 {
		loaded.UDPPort = 0
	}
	if loaded.Quality != "" {
		loaded.Quality = normalizeQualityKey(loaded.Quality)
	}
	if loaded.FPS != 30 && loaded.FPS != 60 && loaded.FPS != 120 {
		loaded.FPS = 0
	}
	if loaded.Codec != "" {
		loaded.Codec = normalizeCodecKey(loaded.Codec)
	}
	if loaded.BitrateMbps != 0 && (loaded.BitrateMbps < 2 || loaded.BitrateMbps > 48) {
		loaded.BitrateMbps = 0
	}
	if loaded.DisplayIndex < 0 || loaded.DisplayIndex >= 16 {
		loaded.DisplayIndex = 0
	}
	return loaded
}

func SaveHostPreferences(p HostPreferences) {
	path := hostPreferencesPath()
	if path == "" {
		return
	}
	if p.PublicHost != "" {
		if norm, ok := normalizePublicHost(p.PublicHost); ok {
			p.PublicHost = norm
		} else {
			p.PublicHost = ""
		}
	}
	if p.UDPPort < 0 || p.UDPPort > 65535 {
		p.UDPPort = 0
	}
	if p.Quality != "" {
		p.Quality = normalizeQualityKey(p.Quality)
	}
	if p.FPS != 30 && p.FPS != 60 && p.FPS != 120 {
		p.FPS = 0
	}
	if p.Codec != "" {
		p.Codec = normalizeCodecKey(p.Codec)
	}
	if p.BitrateMbps != 0 && (p.BitrateMbps < 2 || p.BitrateMbps > 48) {
		p.BitrateMbps = 0
	}
	if p.DisplayIndex < 0 || p.DisplayIndex >= 16 {
		p.DisplayIndex = 0
	}
	data, err := json.Marshal(p)
	if err != nil {
		return
	}
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
	}
}
