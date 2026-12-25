package main

import (
	"fmt"
	"strings"
	"sync"
	"time"
)

type logEntry struct {
	Seq     int64  `json:"seq"`
	Time    string `json:"time"`
	Level   string `json:"level"`
	Message string `json:"message"`
}

type logBuffer struct {
	mu      sync.Mutex
	next    int64
	entries []logEntry
}

const logCapacity = 2000

var logs = &logBuffer{}

func (b *logBuffer) add(level, message string) {
	b.mu.Lock()
	defer b.mu.Unlock()

	b.next++
	b.entries = append(b.entries, logEntry{
		Seq:     b.next,
		Time:    time.Now().Format(time.RFC3339Nano),
		Level:   level,
		Message: message,
	})

	if overflow := len(b.entries) - logCapacity; overflow > 0 {
		b.entries = append([]logEntry(nil), b.entries[overflow:]...)
	}
}

func (b *logBuffer) since(seq int64) []logEntry {
	b.mu.Lock()
	defer b.mu.Unlock()

	out := []logEntry{}

	for _, entry := range b.entries {
		if entry.Seq > seq {
			out = append(out, entry)
		}
	}

	return out
}

func logInfo(format string, args ...any)  { logs.add("info", fmt.Sprintf(format, args...)) }
func logWarn(format string, args ...any)  { logs.add("warn", fmt.Sprintf(format, args...)) }
func logError(format string, args ...any) { logs.add("error", fmt.Sprintf(format, args...)) }

func maskEmail(email string) string {
	name, domain, ok := strings.Cut(strings.TrimSpace(email), "@")
	if !ok || name == "" {
		return "(hidden)"
	}

	letters := []rune(name)

	return string(letters[0]) + strings.Repeat("•", max(1, len(letters)-1)) + "@" + domain
}

func megabytes(bytes int64) string {
	return fmt.Sprintf("%.1f MB", float64(bytes)/1_000_000)
}
