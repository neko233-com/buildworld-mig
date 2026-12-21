package api

import (
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/neko233-com/buildworld/internal/store"
)

// A 200-row build listing over dozens of projects used to issue one project
// query per distinct project; paging the whole list must stay bounded.
func TestLargeBuildListSerializationStaysBounded(t *testing.T) {
	database, err := store.New(filepath.Join(t.TempDir(), "large-list.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer database.Close()

	const projectCount = 25
	const buildCount = 300
	projectIDs := make([]int64, 0, projectCount)
	for index := 0; index < projectCount; index++ {
		project, err := database.CreateProject("list-project-"+strconv.Itoa(index), "", "", "git", "main", "{}", 0, nil, nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		projectIDs = append(projectIDs, project.ID)
	}
	tx, err := database.DB().Begin()
	if err != nil {
		t.Fatal(err)
	}
	largeLog := strings.Repeat("log line\n", 20_000)
	for index := 0; index < buildCount; index++ {
		if _, err := tx.Exec(`INSERT INTO builds (project_id, number, status, trigger, branch, parameters, log) VALUES (?, ?, 'success', 'manual', 'main', '{"SECRET_TOKEN":"x"}', ?)`,
			projectIDs[index%projectCount], index+1, largeLog); err != nil {
			t.Fatal(err)
		}
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}

	handler := &handlers{d: Deps{Store: database}}
	request := httptest.NewRequest(http.MethodGet, "/api/builds?limit=200&include_log=false", nil)
	start := time.Now()
	response := httptest.NewRecorder()
	handler.listBuilds(response, request)
	elapsed := time.Since(start)
	if response.Code != http.StatusOK {
		t.Fatalf("status = %d body = %s", response.Code, response.Body.String())
	}
	if strings.Contains(response.Body.String(), "log line") {
		t.Fatal("build list response leaked durable logs")
	}
	if elapsed > 2*time.Second {
		t.Fatalf("large build list serialization took %s", elapsed)
	}

	start = time.Now()
	single := httptest.NewRecorder()
	handler.getBuild(single, buildLogRequest(1, "/?include_log=false"))
	if single.Code != http.StatusOK || strings.Contains(single.Body.String(), "log line") {
		t.Fatalf("metadata response = %d", single.Code)
	}
	if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
		t.Fatalf("metadata response took %s", elapsed)
	}
}
