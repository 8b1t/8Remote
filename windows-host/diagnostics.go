package main

import (
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"
)

var (
	hostLogMu   sync.Mutex
	hostLogFile *os.File
	hostLogDest string
)

func initHostLog(enableFile bool) {
	hostLogMu.Lock()
	defer hostLogMu.Unlock()
	if !enableFile || hostLogFile != nil {
		return
	}
	var candidates []string
	if exe, err := os.Executable(); err == nil && exe != "" {
		candidates = append(candidates, filepath.Join(filepath.Dir(exe), "8RemoteHost.log"))
	}
	candidates = append(candidates, "8RemoteHost.log")

	for _, p := range candidates {
		f, err := os.OpenFile(p, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err == nil {
			hostLogFile = f
			hostLogDest = p
			_, _ = fmt.Fprintf(f, "\n=== 8RemoteHost session start (%s) ===\n", time.Now().Format(time.RFC3339))
			return
		}
	}
}

func closeHostLog() {
	hostLogMu.Lock()
	defer hostLogMu.Unlock()
	if hostLogFile != nil {
		_ = hostLogFile.Close()
		hostLogFile = nil
	}
}

func hostLogPath() string {
	hostLogMu.Lock()
	defer hostLogMu.Unlock()
	return hostLogDest
}

// hostLogf logs non-secret diagnostic milestones to stdout and the session log file.
// Callers must NEVER pass invite URLs, keys, room IDs, or tickets.
func hostLogf(format string, args ...any) {
	stamp := time.Now().Format("15:04:05.000")
	msg := fmt.Sprintf(format, args...)
	line := fmt.Sprintf("[%s] %s\n", stamp, msg)

	hostLogMu.Lock()
	fmt.Print(line)
	if hostLogFile != nil {
		_, _ = hostLogFile.WriteString(line)
	}
	hostLogMu.Unlock()
}
