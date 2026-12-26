package cli_test

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The seat's gh login creates the label when missing, then labels the linked
// PR, so the server hook can route a CI failure without a GitHub API read.
func TestTaskLinkLabelsPRWithSeat(t *testing.T) {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/v1/meta", func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"api_version":1,"schema_version":22}`))
	})
	mux.HandleFunc("POST /api/v1/tasks/seat-task/link", func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"task":{"id":"seat-task","assignee_id":"worker-a"}}`))
	})
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	seatEnv(t, &seatBoard{server: server})

	bin := t.TempDir()
	log := filepath.Join(bin, "gh.log")
	script := "#!/bin/sh\necho \"$*\" >> " + log + "\n" +
		"[ \"$1\" = label ] && { echo 'label already exists' >&2; exit 1; }\nexit 0\n"
	if err := os.WriteFile(filepath.Join(bin, "gh"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))

	pr := "https://github.com/carverauto/agentboard/pull/278"
	if err := runSeatCommand(t, "task", "link", "seat-task", "--pr", pr); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	calls := strings.Split(strings.TrimSpace(string(raw)), "\n")
	if len(calls) != 2 ||
		!strings.HasPrefix(calls[0], "label create seat:worker-a --repo carverauto/agentboard") ||
		calls[1] != "pr edit "+pr+" --add-label seat:worker-a" {
		t.Fatalf("gh calls = %q", calls)
	}
}
