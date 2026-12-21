package store

import (
	"fmt"
	"strconv"
	"strings"
	"time"
)

const (
	BuildLogRetentionDaysSetting   = "build_log_retention_days"
	DefaultBuildLogRetentionDays   = 30
	MinBuildLogRetentionDays       = 1
	MaxBuildLogRetentionDays       = 3650
	BuildLogRetentionSweepInterval = 6 * time.Hour
	BuildLogExpiredMarker          = "[buildworld] This retained log expired and was removed by the configured retention policy.\n"
)

// ParseBuildLogRetentionDays validates the administrator-facing retention
// setting. A minimum of one day keeps the control useful without allowing a
// mistaken zero value to erase logs immediately.
func ParseBuildLogRetentionDays(value string) (int, error) {
	days, err := strconv.Atoi(strings.TrimSpace(value))
	if err != nil || days < MinBuildLogRetentionDays || days > MaxBuildLogRetentionDays {
		return 0, fmt.Errorf("build_log_retention_days must be between %d and %d days", MinBuildLogRetentionDays, MaxBuildLogRetentionDays)
	}
	return days, nil
}

// GetBuildLogRetentionDays reads the persisted administrator setting and falls
// back to the safe default when an older installation has no setting yet.
func (s *Store) GetBuildLogRetentionDays() (int, error) {
	values, err := s.ListEnvVars("system", nil)
	if err != nil {
		return 0, err
	}
	for _, value := range values {
		if value.Name != BuildLogRetentionDaysSetting {
			continue
		}
		days, parseErr := ParseBuildLogRetentionDays(value.Value)
		if parseErr != nil {
			return DefaultBuildLogRetentionDays, nil
		}
		return days, nil
	}
	return DefaultBuildLogRetentionDays, nil
}

// PurgeExpiredBuildLogs removes only durable log payloads. Build metadata,
// artifacts, and pinned builds remain available for history and audit work.
// The terminal-status guard prevents cleanup from touching active or pending
// builds whose timestamps are not a reliable retention boundary.
func (s *Store) PurgeExpiredBuildLogs(retentionDays int, now time.Time) (int64, error) {
	if retentionDays < MinBuildLogRetentionDays || retentionDays > MaxBuildLogRetentionDays {
		return 0, fmt.Errorf("build log retention must be between %d and %d days", MinBuildLogRetentionDays, MaxBuildLogRetentionDays)
	}
	cutoff := now.Add(-time.Duration(retentionDays) * 24 * time.Hour)
	const eligible = `status IN ('success', 'failed', 'cancelled')
		  AND pinned = 0
		  AND COALESCE(finished_at, started_at) IS NOT NULL
		  AND COALESCE(finished_at, started_at) < ?
		  AND COALESCE(log, '') <> ''
		  AND log <> ?`
	// Rewriting a batch of multi-megabyte log blobs in one transaction would
	// starve every request sharing the single SQLite connection for as long as
	// the sweep runs. Keep each transaction bounded and let other work interleave.
	const purgeBatchSize = 100
	var total int64
	for {
		tx, err := s.db.Begin()
		if err != nil {
			return total, err
		}
		rows, err := tx.Query("SELECT id FROM builds WHERE "+eligible+" LIMIT ?", cutoff, BuildLogExpiredMarker, purgeBatchSize)
		if err != nil {
			tx.Rollback()
			return total, err
		}
		var ids []int64
		for rows.Next() {
			var id int64
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				tx.Rollback()
				return total, err
			}
			ids = append(ids, id)
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			tx.Rollback()
			return total, err
		}
		rows.Close()
		if len(ids) == 0 {
			tx.Rollback()
			return total, nil
		}
		placeholders := strings.TrimSuffix(strings.Repeat("?,", len(ids)), ",")
		args := make([]any, len(ids))
		for index, id := range ids {
			args[index] = id
		}
		if _, err := tx.Exec("DELETE FROM build_log_chunks WHERE build_id IN ("+placeholders+")", args...); err != nil {
			tx.Rollback()
			return total, err
		}
		if _, err := tx.Exec("UPDATE builds SET log = ? WHERE id IN ("+placeholders+")", append([]any{BuildLogExpiredMarker}, args...)...); err != nil {
			tx.Rollback()
			return total, err
		}
		if err := tx.Commit(); err != nil {
			return total, err
		}
		total += int64(len(ids))
	}
}
