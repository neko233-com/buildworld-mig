package store

import (
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

// Performance contracts for large real-world datasets. Each scenario uses the
// same store and SQLite schema as production and asserts an upper bound loose
// enough for slow CI disks while still catching O(dataset) regressions.
const (
	perfLargeBuildRowCount = 600
	perfLargeProjects      = 40
	perfLogCharacters      = BuildLogRetentionCharacters
	perfBudgetSingleMeta   = 15 * time.Millisecond
	perfBudgetListMeta     = 400 * time.Millisecond
	perfBudgetLogTail      = 400 * time.Millisecond
	perfBudgetTimeline     = 600 * time.Millisecond
	perfBudgetNotification = 150 * time.Millisecond
	perfBudgetLatestStatus = 10 * time.Millisecond
	perfBudgetHistoryPage  = 300 * time.Millisecond
	perfBudgetLargeDataset = 20 * time.Second
)

func seedLargePerfStore(t *testing.T) (*Store, []int64) {
	t.Helper()
	started := time.Now()
	data, err := New(filepath.Join(t.TempDir(), "large-perf.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = data.Close() })

	projectIDs := make([]int64, 0, perfLargeProjects)
	for index := 0; index < perfLargeProjects; index++ {
		project, err := data.CreateProject("perf-project-"+strconv.Itoa(index), "", "", "git", "main", "{}", 0, nil, nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		projectIDs = append(projectIDs, project.ID)
	}

	tx, err := data.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	largeLog := strings.Repeat("x", perfLogCharacters)
	// Parameterized log payload so this fixture does not embed a megabyte
	// literal in the test binary.
	for index := 0; index < perfLargeBuildRowCount; index++ {
		projectID := projectIDs[index%len(projectIDs)]
		status := "success"
		if index%3 == 0 {
			status = "failed"
		}
		startedAt := time.Now().Add(-time.Duration(index) * time.Minute)
		finishedAt := startedAt.Add(time.Minute)
		if _, err := tx.Exec(`INSERT INTO builds (project_id, number, status, trigger, branch, commit_sha, parameters, log, started_at, finished_at, duration_ms) VALUES (?, ?, ?, 'manual', 'main', ?, '{}', ?, ?, ?, ?)`,
			projectID, index+1, status, strings.Repeat("a", 40), largeLog, startedAt, finishedAt, int64(60000)); err != nil {
			t.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	// A real timeline at the end of the newest retained log.
	newest, err := data.GetBuildWithoutLog(1)
	if err != nil {
		t.Fatal(err)
	}
	timelineLog := strings.Repeat("plain output line"+"\n", 1000) + "[12:00:00] [build] started" + "\n" + "[12:00:01] [build] done" + "\n"
	if err := data.SetBuildLog(newest.ID, timelineLog); err != nil {
		t.Fatal(err)
	}

	if elapsed := time.Since(started); elapsed > perfBudgetLargeDataset {
		t.Fatalf("seeding large fixture took %s, budget %s", elapsed, perfBudgetLargeDataset)
	}
	return data, projectIDs
}

func TestLargeDatasetBuildProjectionsStayBounded(t *testing.T) {
	data, projectIDs := seedLargePerfStore(t)

	// Metadata reads must not materialize the retained log blob.
	start := time.Now()
	for index := 0; index < 20; index++ {
		build, err := data.GetBuildWithoutLog(int64(index + 1))
		if err != nil {
			t.Fatal(err)
		}
		if build.Log != "" || build.Status == "" {
			t.Fatalf("metadata build = %#v", build)
		}
	}
	if elapsed := time.Since(start) / 20; elapsed > perfBudgetSingleMeta {
		t.Fatalf("GetBuildWithoutLog average %s, budget %s", elapsed, perfBudgetSingleMeta)
	}

	start = time.Now()
	builds, err := data.ListBuildsWithoutLog(200)
	if err != nil || len(builds) != 200 {
		t.Fatalf("ListBuildsWithoutLog len = %d, err=%v", len(builds), err)
	}
	for _, build := range builds {
		if build.Log != "" {
			t.Fatal("ListBuildsWithoutLog returned a log body")
		}
	}
	if elapsed := time.Since(start); elapsed > perfBudgetListMeta {
		t.Fatalf("ListBuildsWithoutLog(200) took %s, budget %s", elapsed, perfBudgetListMeta)
	}

	start = time.Now()
	status, err := data.GetLatestBuildStatusByProject(projectIDs[0])
	if err != nil || status == "" {
		t.Fatalf("latest status = %q, err=%v", status, err)
	}
	if elapsed := time.Since(start); elapsed > perfBudgetLatestStatus {
		t.Fatalf("GetLatestBuildStatusByProject took %s, budget %s", elapsed, perfBudgetLatestStatus)
	}

	projects, err := data.GetProjectsByIDs(projectIDs)
	if err != nil || len(projects) != len(projectIDs) {
		t.Fatalf("GetProjectsByIDs len = %d, err=%v", len(projects), err)
	}
}

func TestLargeDatasetLogTailAndHistoryStayBounded(t *testing.T) {
	data, _ := seedLargePerfStore(t)

	start := time.Now()
	tail, err := data.GetBuildLogTail(1, BuildLogViewMaxLines, BuildLogViewMaxCharacters)
	if err != nil {
		t.Fatal(err)
	}
	if utf8.RuneCountInString(tail.Log) > BuildLogViewMaxCharacters || strings.Contains(tail.Log, "\x00") {
		t.Fatalf("tail length = %d", utf8.RuneCountInString(tail.Log))
	}
	if elapsed := time.Since(start); elapsed > perfBudgetLogTail {
		t.Fatalf("GetBuildLogTail took %s, budget %s", elapsed, perfBudgetLogTail)
	}

	start = time.Now()
	page, err := data.GetBuildLogPage(t.Context(), 1, 0, 500, 128*1024)
	if err != nil {
		t.Fatal(err)
	}
	if page.Log == "" || len(page.Log) > 128*1024 {
		t.Fatalf("history page length = %d", len(page.Log))
	}
	if elapsed := time.Since(start); elapsed > perfBudgetHistoryPage {
		t.Fatalf("GetBuildLogPage took %s, budget %s", elapsed, perfBudgetHistoryPage)
	}
}

func TestLargeDatasetNotificationFeedCountsAreBounded(t *testing.T) {
	data, _ := seedLargePerfStore(t)
	channels, err := data.ListNotificationChannels()
	if err != nil || len(channels) == 0 {
		t.Fatalf("channels = %#v, err=%v", channels, err)
	}
	user, err := data.CreateUser("perf-reader", "perf-reader@example.test", "unused", "viewer")
	if err != nil {
		t.Fatal(err)
	}
	buildID := int64(1)
	tx, err := data.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	for index := 0; index < 5000; index++ {
		if _, err := tx.Exec(`INSERT INTO notification_events (channel_id, build_id, event_type, payload, status, delivered_at) VALUES (?, ?, 'build.completed', '{"status":"success"}', 'delivered', ?)`,
			channels[0].ID, buildID, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}

	start := time.Now()
	feed, err := data.GetInAppNotificationFeed(user.ID, 30)
	if err != nil {
		t.Fatal(err)
	}
	if feed.Unread != 100 || len(feed.Items) != 30 {
		t.Fatalf("feed = %#v", feed)
	}
	if elapsed := time.Since(start); elapsed > perfBudgetNotification {
		t.Fatalf("GetInAppNotificationFeed took %s, budget %s", elapsed, perfBudgetNotification)
	}
}
