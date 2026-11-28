package cli_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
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

// reset replaces the frame scripts while keeping the same server URL, so
// successive waits share one board.
func (b *waitBoard) reset(next *waitBoard) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.messages = next.messages
	b.tasks = next.tasks
}

// observed returns a locked copy of the recorded requests; a watch handler can
// still be recording after the wait returns.
func (b *waitBoard) observed() (map[string]string, int) {
	b.mu.Lock()
	defer b.mu.Unlock()
	queries := make(map[string]string, len(b.queries))
	for k, v := range b.queries {
		queries[k] = v
	}
	return queries, b.writes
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
	if queries, _ := board.observed(); queries["/api/v1/messages/watch"] != "to=fixture-sender&unread=true" {
		t.Fatalf("message watch query %q", queries["/api/v1/messages/watch"])
	}

	// The same unread DM is not reported twice; a claimed or terminal task never wakes.
	wake, err = runWait(t, state, "--timeout", "300ms")
	if err != nil || wake.Wake.Reason != "timeout" || len(wake.Wake.Messages) != 0 || len(wake.Wake.Tasks) != 0 {
		t.Fatalf("repeat wait %+v err %v", wake, err)
	}
	if _, writes := board.observed(); writes != 0 {
		t.Fatalf("wait issued %d write requests", writes)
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
	board.reset(&waitBoard{
		messages: [][]string{{noMessages}},
		tasks: [][]string{{
			`{"tasks":[{"id":"fixture-new","status":"in_progress","claimed_at":"2026-01-01T00:00:00Z","claim_expired":false}]}`,
			`{"tasks":[{"id":"fixture-new","status":"in_progress","claimed_at":"2026-01-01T00:00:00Z","claim_expired":true}]}`,
		}},
	})
	wake, err = runWait(t, state)
	if err != nil || len(wake.Wake.Tasks) != 1 || wake.Wake.Tasks[0].Trigger != "claim.expired" {
		t.Fatalf("expiry wake %+v err %v", wake, err)
	}

	// A DM committed while the stream was down is delivered by the reconnect snapshot.
	board.reset(&waitBoard{messages: [][]string{{noMessages, "close"}, {`{"messages":[{"id":9,"sender_id":"fixture-peer","kind":"note","task_id":null}]}`}}})
	wake, err = runWait(t, state, "--no-tasks")
	if err != nil || len(wake.Wake.Messages) != 1 || wake.Wake.Messages[0].ID != 9 {
		t.Fatalf("reconnect DM wake %+v err %v", wake, err)
	}
}

func wakeIDs(wake waitWake) (messages []int64, tasks []string) {
	for _, m := range wake.Wake.Messages {
		messages = append(messages, m.ID)
	}
	for _, task := range wake.Wake.Tasks {
		tasks = append(tasks, task.ID+" "+task.Trigger)
	}
	return messages, tasks
}

func TestWaitWakesOnUnreportedLowerIDMessage(t *testing.T) {
	state := filepath.Join(t.TempDir(), "wait.json")
	board := &waitBoard{messages: [][]string{{`{"messages":[{"id":9,"sender_id":"fixture-peer","kind":"note","task_id":null}]}`}}}
	board.serve(t)
	if wake, err := runWait(t, state, "--no-tasks"); err != nil || len(wake.Wake.Messages) != 1 || wake.Wake.Messages[0].ID != 9 {
		t.Fatalf("first DM wake %+v err %v", wake, err)
	}

	// A decision answer that committed after a higher-ID peer DM still wakes;
	// the already reported DM is not repeated.
	board.reset(&waitBoard{messages: [][]string{{`{"messages":[{"id":5,"sender_id":"fixture-captain","kind":"note","task_id":null},{"id":9,"sender_id":"fixture-peer","kind":"note","task_id":null}]}`}}})
	wake, err := runWait(t, state, "--no-tasks")
	if messages, _ := wakeIDs(wake); err != nil || fmt.Sprint(messages) != "[5]" {
		t.Fatalf("late lower-ID DM wake %+v err %v", wake, err)
	}
}

func TestWaitWakesAgainForANewClaimOrAssignment(t *testing.T) {
	state := filepath.Join(t.TempDir(), "wait.json")
	expired := func(claimedAt string) string {
		return `{"tasks":[{"id":"fixture-task","status":"in_progress","assigner_id":null,"claimed_at":"` + claimedAt + `","claim_expires_at":"` + claimedAt + `","claim_expired":true}]}`
	}
	board := &waitBoard{messages: [][]string{{noMessages}}, tasks: [][]string{{expired("2026-01-01T00:00:00Z")}}}
	board.serve(t)
	if _, tasks := wakeIDs(mustWait(t, state)); fmt.Sprint(tasks) != "[fixture-task claim.expired]" {
		t.Fatalf("first expiry %v", tasks)
	}

	// The seat reclaims and that claim expires too: within one wait.
	board.reset(&waitBoard{messages: [][]string{{noMessages}}, tasks: [][]string{{
		`{"tasks":[{"id":"fixture-task","status":"in_progress","assigner_id":null,"claimed_at":"2026-01-02T00:00:00Z","claim_expires_at":"2026-01-02T02:00:00Z","claim_expired":false}]}`,
		expired("2026-01-02T00:00:00Z"),
	}}})
	if _, tasks := wakeIDs(mustWait(t, state)); fmt.Sprint(tasks) != "[fixture-task claim.expired]" {
		t.Fatalf("re-expiry after re-claim %v", tasks)
	}

	// ... and between waits, seen only in the next start snapshot.
	board.reset(&waitBoard{messages: [][]string{{noMessages}}, tasks: [][]string{{expired("2026-01-03T00:00:00Z")}}})
	if _, tasks := wakeIDs(mustWait(t, state)); fmt.Sprint(tasks) != "[fixture-task claim.expired]" {
		t.Fatalf("re-expiry at start %v", tasks)
	}

	// An assignment removed and then made again wakes again.
	assigned := `{"tasks":[{"id":"fixture-task","status":"assigned","assigner_id":"fixture-captain","claimed_at":null,"claim_expires_at":null,"claim_expired":false}]}`
	board.reset(&waitBoard{messages: [][]string{{noMessages}}, tasks: [][]string{{assigned}}})
	if _, tasks := wakeIDs(mustWait(t, state)); fmt.Sprint(tasks) != "[fixture-task task.assigned]" {
		t.Fatalf("assignment %v", tasks)
	}
	board.reset(&waitBoard{messages: [][]string{{noMessages}}, tasks: [][]string{{noTasks, assigned}}})
	if _, tasks := wakeIDs(mustWait(t, state)); fmt.Sprint(tasks) != "[fixture-task task.assigned]" {
		t.Fatalf("reassignment %v", tasks)
	}
}

func mustWait(t *testing.T, state string) waitWake {
	t.Helper()
	wake, err := runWait(t, state, "--timeout", "5s")
	if err != nil || wake.Wake.Reason != "event" {
		t.Fatalf("wait %+v err %v", wake, err)
	}
	return wake
}

func TestWaitTimeoutCoversPreflight(t *testing.T) {
	release := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}))
	t.Cleanup(server.Close)
	t.Cleanup(func() { close(release) })
	t.Setenv("AGENTBOARD_URL", server.URL)
	t.Setenv("AGENTBOARD_TOKEN_FILE", "")
	t.Setenv("AGENTBOARD_TOKEN", "")
	t.Setenv("AGENT_ID", "fixture-sender")
	t.Setenv("AGENTBOARD_MODEL", "fixture-model")
	t.Setenv("AGENTBOARD_HARNESS", "codex")

	started := time.Now()
	wake, err := runWait(t, filepath.Join(t.TempDir(), "wait.json"), "--timeout", "300ms")
	if err != nil || wake.Wake.Reason != "timeout" || time.Since(started) > 3*time.Second {
		t.Fatalf("preflight timeout %+v err %v after %s", wake, err, time.Since(started))
	}
}

func TestWaitStateIsScopedToTheBoard(t *testing.T) {
	state := filepath.Join(t.TempDir(), "wait.json")
	pending := `{"messages":[{"id":7,"sender_id":"fixture-peer","kind":"note","task_id":null}]}`
	(&waitBoard{messages: [][]string{{pending}}}).serve(t)
	if wake, err := runWait(t, state, "--no-tasks"); err != nil || len(wake.Wake.Messages) != 1 {
		t.Fatalf("first board wake %+v err %v", wake, err)
	}

	// Another board's message 7 is different work and still wakes.
	(&waitBoard{messages: [][]string{{pending}}}).serve(t)
	wake, err := runWait(t, state, "--no-tasks", "--timeout", "5s")
	if messages, _ := wakeIDs(wake); err != nil || wake.Wake.Reason != "event" || fmt.Sprint(messages) != "[7]" {
		t.Fatalf("second board wake %+v err %v", wake, err)
	}
}
