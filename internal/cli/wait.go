package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"time"

	"github.com/spf13/cobra"
)

// waitCommand blocks until board work addressed to the calling agent appears,
// prints one wake record and exits. It runs on the existing post-commit watch
// streams (Postgres NOTIFY -> PubSub -> NDJSON snapshot), so it never polls
// on a client timer. A harness that resumes the session when a background
// command exits (Claude Code run_in_background, a supervisor) gets an event-
// driven wake from it. Waiting never acknowledges a message or touches a claim.
func (c *commands) waitCommand() *cobra.Command {
	var timeout time.Duration
	var statePath string
	var noTasks bool
	cmd := &cobra.Command{
		Use:   "wait",
		Short: "Block until a DM, task order, decision answer or assignment reaches this agent, then exit",
		Long: `Block until board work addressed to this agent appears, print one wake
record and exit 0.

Wakes on: an unread direct message (DMs, task orders and decision answers
all arrive this way) newer than the last one reported, a task assigned to this
agent that it has not claimed, and a claim of this agent's that expired.

Each (re)connect starts from a full snapshot, so work committed between waits
or during a disconnect is reported at once. A small local state file records
what was already reported so the next wait does not repeat it. Waiting is
read-only: it never marks a message read and never claims or renews a task.

Run it as a background command at the end of each turn; the harness resumes
the session when it exits.`,
		Args: cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			if statePath == "" {
				path, err := defaultWaitStatePath(c.cfg.Actor.ID)
				if err != nil {
					return err
				}
				statePath = path
			}
			return c.wait(cmd, statePath, timeout, !noTasks)
		},
	}
	cmd.Flags().DurationVar(&timeout, "timeout", 0, "Optional backstop: exit with reason \"timeout\" after this long (0 waits indefinitely)")
	cmd.Flags().StringVar(&statePath, "state", "", "Reported-wake state file (default $XDG_STATE_HOME/agentboard/wait/AGENT.json)")
	cmd.Flags().BoolVar(&noTasks, "no-tasks", false, "Wake on direct messages only (one watch stream instead of two)")
	return cmd
}

func defaultWaitStatePath(agent string) (string, error) {
	base := os.Getenv("XDG_STATE_HOME")
	if base == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return "", fmt.Errorf("Cannot resolve the wait state directory; pass --state: %w", err)
		}
		base = filepath.Join(home, ".local", "state")
	}
	return filepath.Join(base, "agentboard", "wait", agent+".json"), nil
}

// waitState is what earlier waits already reported. MessageID is the highest
// reported DM; Tasks keeps the last observed wake-relevant flags per task so
// a wake fires only on a transition into an actionable state.
type waitState struct {
	MessageID int64                    `json:"message_id"`
	Tasks     map[string]waitTaskFlags `json:"tasks"`
}

type waitTaskFlags struct {
	Unclaimed    bool `json:"unclaimed"`
	ClaimExpired bool `json:"claim_expired"`
}

type waitMessage struct {
	ID     int64   `json:"id"`
	Sender string  `json:"sender_id"`
	Kind   string  `json:"kind"`
	Task   *string `json:"task_id"`
}

type waitTask struct {
	ID           string  `json:"id"`
	Status       string  `json:"status"`
	ClaimedAt    *string `json:"claimed_at"`
	ClaimExpired bool    `json:"claim_expired"`
}

type waitTaskWake struct {
	ID      string `json:"id"`
	Status  string `json:"status"`
	Trigger string `json:"trigger"`
}

type waitResult struct {
	Agent      string         `json:"agent"`
	Reason     string         `json:"reason"`
	Messages   []waitMessage  `json:"messages"`
	Tasks      []waitTaskWake `json:"tasks"`
	ObservedAt string         `json:"observed_at"`
}

func loadWaitState(path string) (waitState, error) {
	state := waitState{Tasks: map[string]waitTaskFlags{}}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return state, nil
	}
	if err != nil {
		return state, err
	}
	if err := json.Unmarshal(data, &state); err != nil {
		return state, fmt.Errorf("Wait state %s is unreadable; remove it to report all pending work again: %w", path, err)
	}
	if state.Tasks == nil {
		state.Tasks = map[string]waitTaskFlags{}
	}
	return state, nil
}

func saveWaitState(path string, state waitState) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	data, _ := json.Marshal(state)
	tmp, err := os.CreateTemp(filepath.Dir(path), ".wait-*.json")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

// waitTracker evaluates snapshots from both streams against what earlier
// waits reported. The first snapshot that yields work ends the wait.
type waitTracker struct {
	mu       sync.Mutex
	state    waitState
	observed map[string]waitTaskFlags
	result   *waitResult
}

func (t *waitTracker) messages(records []waitMessage) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.result != nil {
		return true
	}
	var fresh []waitMessage
	for _, m := range records {
		if m.ID > t.state.MessageID {
			fresh = append(fresh, m)
		}
	}
	if len(fresh) == 0 {
		return false
	}
	sort.Slice(fresh, func(i, j int) bool { return fresh[i].ID < fresh[j].ID })
	t.result = &waitResult{Reason: "event", Messages: fresh, Tasks: []waitTaskWake{}}
	t.state.MessageID = fresh[len(fresh)-1].ID
	return true
}

func (t *waitTracker) tasks(records []waitTask) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.result != nil {
		return true
	}
	observed := map[string]waitTaskFlags{}
	var wakes []waitTaskWake
	for _, task := range records {
		if task.Status == "done" || task.Status == "cancelled" {
			continue
		}
		now := waitTaskFlags{Unclaimed: task.ClaimedAt == nil, ClaimExpired: task.ClaimExpired}
		observed[task.ID] = now
		before := t.state.Tasks[task.ID]
		switch {
		case now.Unclaimed && !before.Unclaimed:
			wakes = append(wakes, waitTaskWake{ID: task.ID, Status: task.Status, Trigger: "task.assigned"})
		case now.ClaimExpired && !before.ClaimExpired:
			wakes = append(wakes, waitTaskWake{ID: task.ID, Status: task.Status, Trigger: "claim.expired"})
		}
	}
	t.observed = observed
	if len(wakes) == 0 {
		return false
	}
	sort.Slice(wakes, func(i, j int) bool { return wakes[i].ID < wakes[j].ID })
	t.result = &waitResult{Reason: "event", Messages: []waitMessage{}, Tasks: wakes}
	return true
}

func (c *commands) wait(cmd *cobra.Command, statePath string, timeout time.Duration, withTasks bool) error {
	state, err := loadWaitState(statePath)
	if err != nil {
		return err
	}
	api, err := c.watchClient(cmd, 2)
	if err != nil {
		return err
	}
	defer api.Close()

	ctx, cancel := context.WithCancel(cmd.Context())
	if timeout > 0 {
		ctx, cancel = context.WithTimeout(cmd.Context(), timeout)
	}
	defer cancel()

	tracker := &waitTracker{state: state}
	streams := []func() error{func() error {
		q := url.Values{"to": {c.cfg.Actor.ID}, "unread": {"true"}}
		return follow(ctx, cmd.ErrOrStderr(), api, "messages", q, func(line []byte, _ bool) (bool, error) {
			var snapshot struct {
				Messages []waitMessage `json:"messages"`
			}
			if err := json.Unmarshal(line, &snapshot); err != nil {
				return false, errWatchFrame{err}
			}
			return tracker.messages(snapshot.Messages), nil
		})
	}}
	if withTasks {
		streams = append(streams, func() error {
			q := url.Values{"owner": {c.cfg.Actor.ID}}
			return follow(ctx, cmd.ErrOrStderr(), api, "tasks", q, func(line []byte, _ bool) (bool, error) {
				var snapshot struct {
					Tasks []waitTask `json:"tasks"`
				}
				if err := json.Unmarshal(line, &snapshot); err != nil {
					return false, errWatchFrame{err}
				}
				return tracker.tasks(snapshot.Tasks), nil
			})
		})
	}

	errs := make(chan error, len(streams))
	for _, stream := range streams {
		go func(run func() error) {
			err := run()
			cancel()
			errs <- err
		}(stream)
	}
	var first error
	for range streams {
		if err := <-errs; err != nil && first == nil {
			first = err
		}
	}

	tracker.mu.Lock()
	result := tracker.result
	if tracker.observed != nil {
		tracker.state.Tasks = tracker.observed
	}
	state = tracker.state
	tracker.mu.Unlock()

	if result == nil {
		if first != nil {
			return first
		}
		if !errors.Is(ctx.Err(), context.DeadlineExceeded) {
			// Interrupted by the caller (signal or parent context).
			return cmd.Context().Err()
		}
		result = &waitResult{Reason: "timeout", Messages: []waitMessage{}, Tasks: []waitTaskWake{}}
	}
	if err := saveWaitState(statePath, state); err != nil {
		return fmt.Errorf("Wake observed but its state could not be saved; the next wait will report it again: %w", err)
	}
	result.Agent = c.cfg.Actor.ID
	result.ObservedAt = time.Now().UTC().Format(time.RFC3339)
	return c.writeWait(cmd.OutOrStdout(), result)
}

func (c *commands) writeWait(w io.Writer, result *waitResult) error {
	if c.json {
		encoded, _ := json.Marshal(map[string]any{"wake": result})
		_, err := fmt.Fprintln(w, string(encoded))
		return err
	}
	fmt.Fprintf(w, "wake %s for %s\n", result.Reason, result.Agent)
	for _, m := range result.Messages {
		task := ""
		if m.Task != nil {
			task = " task " + *m.Task
		}
		fmt.Fprintf(w, "message %d from %s (%s)%s\n", m.ID, m.Sender, m.Kind, task)
	}
	for _, t := range result.Tasks {
		fmt.Fprintf(w, "task %s %s (%s)\n", t.ID, t.Trigger, t.Status)
	}
	return nil
}
