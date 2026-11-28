package cli_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/carverauto/agentboard/internal/cli"
)

type waitWake struct {
	Wake struct {
		Agent    string `json:"agent"`
		Reason   string `json:"reason"`
		Messages []struct {
			ID int64 `json:"id"`
		} `json:"messages"`
		Tasks []struct {
			ID      string `json:"id"`
			Trigger string `json:"trigger"`
		} `json:"tasks"`
	} `json:"wake"`
}

// waitBoard serves the two watch streams from per-connection frame scripts.
// Each connection writes its frames (with a pause between them) and then holds
// the stream open until the client goes away, like the real server.
type waitBoard struct {
	mu       sync.Mutex
	messages [][]string
	tasks    [][]string
	queries  map[string]string
	writes   int
}

func (b *waitBoard) next(script *[][]string) []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(*script) == 0 {
		return nil
	}
	frames := (*script)[0]
	if len(*script) > 1 {
		*script = (*script)[1:]
	}
	return frames
}

func (b *waitBoard) serve(t *testing.T) {
	b.queries = map[string]string{}
	messageTriageServer(t, 2, func(w http.ResponseWriter, r *http.Request) {
		b.mu.Lock()
		if r.Method != http.MethodGet {
			b.writes++
		}
		b.queries[r.URL.Path] = r.URL.RawQuery
		b.mu.Unlock()
		var frames []string
		switch r.URL.Path {
		case "/api/v1/messages/watch":
			frames = b.next(&b.messages)
		case "/api/v1/tasks/watch":
			frames = b.next(&b.tasks)
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL)
			return
		}
		w.Header().Set("Content-Type", "application/x-ndjson")
		for i, frame := range frames {
			if frame == "close" {
				return
			}
			if i > 0 {
				time.Sleep(50 * time.Millisecond)
			}
			fmt.Fprintln(w, frame)
			w.(http.Flusher).Flush()
		}
		<-r.Context().Done()
	})
}

func runWait(t *testing.T, state string, args ...string) (waitWake, error) {
	t.Helper()
	root := cli.NewRoot()
	var out bytes.Buffer
	root.SetOut(&out)
	root.SetErr(&bytes.Buffer{})
	root.SetArgs(append([]string{"wait", "--json", "--state", state}, args...))
	var wake waitWake
	if err := root.Execute(); err != nil {
		return wake, err
	}
	if err := json.Unmarshal(out.Bytes(), &wake); err != nil {
		t.Fatalf("wake output %q: %v", out.String(), err)
	}
	return wake, nil
}

const (
	noMessages = `{"messages":[]}`
	noTasks    = `{"tasks":[]}`
)

func TestWaitReportsPendingWorkOnceAndIsReadOnly(t *testing.T) {
	board := &waitBoard{
		messages: [][]string{{`{"messages":[{"id":7,"sender_id":"fixture-peer","kind":"task_order","task_id":"fixture-task"}]}`}},
		tasks:    [][]string{{`{"tasks":[{"id":"fixture-claimed","status":"in_progress","claimed_at":"2026-01-01T00:00:00Z","claim_expired":false},{"id":"fixture-done","status":"done","claimed_at":null,"claim_expired":false}]}`}},
	}
	board.serve(t)
	state := filepath.Join(t.TempDir(), "wait.json")

	wake, err := runWait(t, state)
	if err != nil || wake.Wake.Reason != "event" || wake.Wake.Agent != "fixture-sender" ||
		len(wake.Wake.Messages) != 1 || wake.Wake.Messages[0].ID != 7 || len(wake.Wake.Tasks) != 0 {
		t.Fatalf("pending DM wake %+v err %v", wake, err)
	}
	if board.queries["/api/v1/messages/watch"] != "to=fixture-sender&unread=true" {
		t.Fatalf("message watch query %q", board.queries["/api/v1/messages/watch"])
	}

	// The same unread DM is not reported twice; a claimed or terminal task never wakes.
	wake, err = runWait(t, state, "--timeout", "300ms")
	if err != nil || wake.Wake.Reason != "timeout" || len(wake.Wake.Messages) != 0 || len(wake.Wake.Tasks) != 0 {
		t.Fatalf("repeat wait %+v err %v", wake, err)
	}
	if board.writes != 0 {
		t.Fatalf("wait issued %d write requests", board.writes)
	}
}

func TestWaitWakesOnCommitsAfterSubscribing(t *testing.T) {
	state := filepath.Join(t.TempDir(), "wait.json")
	// A new assignment arrives on the open stream after an empty first snapshot.
	board := &waitBoard{
		messages: [][]string{{noMessages}},
		tasks:    [][]string{{noTasks, `{"tasks":[{"id":"fixture-new","status":"ready","claimed_at":null,"claim_expired":false}]}`}},
	}
	board.serve(t)
	wake, err := runWait(t, state)
	if err != nil || len(wake.Wake.Tasks) != 1 || wake.Wake.Tasks[0].ID != "fixture-new" || wake.Wake.Tasks[0].Trigger != "task.assigned" {
		t.Fatalf("assignment wake %+v err %v", wake, err)
	}

	// After the agent claims it, an expired claim wakes once; the reported
	// assignment is not repeated.
	board = &waitBoard{
		messages: [][]string{{noMessages}},
		tasks: [][]string{{
			`{"tasks":[{"id":"fixture-new","status":"in_progress","claimed_at":"2026-01-01T00:00:00Z","claim_expired":false}]}`,
			`{"tasks":[{"id":"fixture-new","status":"in_progress","claimed_at":"2026-01-01T00:00:00Z","claim_expired":true}]}`,
		}},
	}
	board.serve(t)
	wake, err = runWait(t, state)
	if err != nil || len(wake.Wake.Tasks) != 1 || wake.Wake.Tasks[0].Trigger != "claim.expired" {
		t.Fatalf("expiry wake %+v err %v", wake, err)
	}

	// A DM committed while the stream was down is delivered by the reconnect snapshot.
	board = &waitBoard{messages: [][]string{{noMessages, "close"}, {`{"messages":[{"id":9,"sender_id":"fixture-peer","kind":"note","task_id":null}]}`}}}
	board.serve(t)
	wake, err = runWait(t, state, "--no-tasks")
	if err != nil || len(wake.Wake.Messages) != 1 || wake.Wake.Messages[0].ID != 9 {
		t.Fatalf("reconnect DM wake %+v err %v", wake, err)
	}
}
