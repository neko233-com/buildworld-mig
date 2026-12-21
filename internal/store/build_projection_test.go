package store

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestBuildListWithoutLogProjection(t *testing.T) {
	data, build := newBuildLogTestStore(t)
	logText := "first line\n" + strings.Repeat("payload\n", 2000)
	if err := data.SetBuildLog(build.ID, logText); err != nil {
		t.Fatal(err)
	}

	full, err := data.GetBuild(build.ID)
	if err != nil {
		t.Fatal(err)
	}
	if full.Log != logText {
		t.Fatalf("GetBuild log length = %d, want %d", len(full.Log), len(logText))
	}

	withoutLog, err := data.GetBuildWithoutLog(build.ID)
	if err != nil {
		t.Fatal(err)
	}
	if withoutLog.Log != "" || withoutLog.ID != full.ID || withoutLog.ProjectID != full.ProjectID || withoutLog.Number != full.Number || withoutLog.Status != full.Status {
		t.Fatalf("GetBuildWithoutLog = %#v", withoutLog)
	}

	global, err := data.ListBuildsWithoutLog(10)
	if err != nil || len(global) != 1 || global[0].Log != "" || global[0].ID != build.ID {
		t.Fatalf("ListBuildsWithoutLog = %#v, err=%v", global, err)
	}
	byProject, err := data.ListBuildsByProjectWithoutLog(build.ProjectID)
	if err != nil || len(byProject) != 1 || byProject[0].Log != "" || byProject[0].ID != build.ID {
		t.Fatalf("ListBuildsByProjectWithoutLog = %#v, err=%v", byProject, err)
	}

	fullGlobal, err := data.ListBuilds(10)
	if err != nil || len(fullGlobal) != 1 || fullGlobal[0].Log != logText {
		t.Fatalf("ListBuilds lost the log, err=%v", err)
	}
	fullByProject, err := data.ListBuildsByProject(build.ProjectID)
	if err != nil || len(fullByProject) != 1 || fullByProject[0].Log != logText {
		t.Fatalf("ListBuildsByProject lost the log, err=%v", err)
	}
}

func TestLatestBuildStatusByProjectUsesNewestBuild(t *testing.T) {
	data, build := newBuildLogTestStore(t)
	if err := data.UpdateBuildStatus(build.ID, "success"); err != nil {
		t.Fatal(err)
	}
	newest, err := data.CreateBuild(build.ProjectID, 2, "manual", "main", "", "", nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := data.UpdateBuildStatus(newest.ID, "failed"); err != nil {
		t.Fatal(err)
	}
	status, err := data.GetLatestBuildStatusByProject(build.ProjectID)
	if err != nil || status != "failed" {
		t.Fatalf("latest status = %q, err=%v", status, err)
	}
	if _, err := data.GetLatestBuildStatusByProject(999999); err == nil {
		t.Fatal("expected an error for a project without builds")
	}
}

func TestGetProjectsByIDsDeduplicatesAndSkipsMissing(t *testing.T) {
	data, build := newBuildLogTestStore(t)
	second, err := data.CreateProject("second-project", "", "", "git", "main", "{}", 0, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	projects, err := data.GetProjectsByIDs([]int64{build.ProjectID, second.ID, build.ProjectID, 999999})
	if err != nil {
		t.Fatal(err)
	}
	if len(projects) != 2 || projects[build.ProjectID] == nil || projects[second.ID] == nil {
		t.Fatalf("projects = %#v", projects)
	}
	if projects[build.ProjectID].Name == "" || projects[second.ID].Name != "second-project" {
		t.Fatalf("project names = %#v", projects)
	}
	if _, exists := projects[999999]; exists {
		t.Fatal("missing project was returned")
	}
	if empty, err := data.GetProjectsByIDs(nil); err != nil || len(empty) != 0 {
		t.Fatalf("empty lookup = %#v, err=%v", empty, err)
	}
}

func BenchmarkBuildListProjection(b *testing.B) {
	data, err := New(filepath.Join(b.TempDir(), "build-projection-benchmark.db"))
	if err != nil {
		b.Fatal(err)
	}
	b.Cleanup(func() { _ = data.Close() })
	project, err := data.CreateProject("projection-benchmark", "", "", "git", "main", "{}", 0, nil, nil, nil)
	if err != nil {
		b.Fatal(err)
	}
	build, err := data.CreateBuild(project.ID, 1, "manual", "main", "", "", nil, nil)
	if err != nil {
		b.Fatal(err)
	}
	if err := data.SetBuildLog(build.ID, strings.Repeat("x", BuildLogRetentionCharacters)); err != nil {
		b.Fatal(err)
	}
	b.Run("full", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			if _, err := data.GetBuild(build.ID); err != nil {
				b.Fatal(err)
			}
		}
	})
	b.Run("without-log", func(b *testing.B) {
		for i := 0; i < b.N; i++ {
			if _, err := data.GetBuildWithoutLog(build.ID); err != nil {
				b.Fatal(err)
			}
		}
	})
}
