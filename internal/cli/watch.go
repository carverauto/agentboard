package cli

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"time"

	"github.com/carverauto/agentboard/internal/client"
	"github.com/carverauto/agentboard/internal/config"
	"github.com/spf13/cobra"
)

func (c *commands) watchCommand(resource string, filters []string) *cobra.Command {
	cmd := &cobra.Command{Use: "watch", Short: "Watch full filtered snapshots; reconnect reloads durable state", Args: cobra.NoArgs}
	values := map[string]*string{}
	for _, key := range filters {
		v := new(string)
		values[key] = v
		cmd.Flags().StringVar(v, key, "", "Filter by "+key)
	}
	if resource == "messages" {
		cmd.Flags().Bool("unread", false, "Unread direct messages only")
	}
	cmd.RunE = func(cmd *cobra.Command, args []string) error {
		q := url.Values{}
		for k, v := range values {
			if *v != "" {
				q.Set(k, *v)
			}
		}
		messageQuery(cmd, q)
		return c.watch(cmd, resource, q)
	}
	return cmd
}
func (c *commands) watch(cmd *cobra.Command, resource string, q url.Values) error {
	if resource == "quota" {
		if stale := c.staleAfter(cmd); stale != "" {
			q.Set("stale_after", stale)
		}
	}
	required := 2
	if resource == "quota" {
		required = 3
	}
	api, err := c.watchClient(cmd.Context(), required)
	if err != nil {
		return err
	}
	defer api.Close()
	return follow(cmd.Context(), cmd.ErrOrStderr(), api, resource, q, func(line []byte, reconnect bool) (bool, error) {
		var snapshot map[string]any
		if err := json.Unmarshal(line, &snapshot); err != nil {
			return false, errWatchFrame{err}
		}
		if reconnect {
			snapshot["reason"] = "reconnect"
		}
		encoded, _ := json.Marshal(snapshot)
		return false, c.output(cmd.OutOrStdout(), encoded)
	})
}

// watchClient opens an API client for the caller's own watch streams after
// checking the caller identity and the server's watch schema floor.
func (c *commands) watchClient(ctx context.Context, required int) (*client.Client, error) {
	if !config.ValidID(c.cfg.Actor.ID) {
		return nil, errors.New("Watch requires a valid --agent / AGENT_ID")
	}
	api, err := client.New(c.cfg)
	if err != nil {
		return nil, err
	}
	meta, err := api.JSON(ctx, "GET", "meta", nil, nil)
	if err != nil {
		api.Close()
		return nil, err
	}
	var version struct {
		API    int `json:"api_version"`
		Schema int `json:"schema_version"`
	}
	if json.Unmarshal(meta, &version) != nil || version.API != 1 || version.Schema < required {
		api.Close()
		return nil, &client.Error{Code: "schema_unavailable", Message: fmt.Sprintf("Watch requires API v1 and schema %d or later", required)}
	}
	return api, nil
}

// errWatchFrame marks an unparseable stream frame. The stream is reopened,
// which reloads durable state, instead of ending the follow loop.
type errWatchFrame struct{ error }

// follow reads one resource's NDJSON snapshot stream and hands each snapshot
// to handle. Every (re)connect starts with a full snapshot of durable state,
// so a change committed while disconnected is never lost. A handler error
// other than errWatchFrame ends the loop; done=true ends it cleanly.
func follow(ctx context.Context, stderr io.Writer, api *client.Client, resource string, q url.Values, handle func(line []byte, reconnect bool) (bool, error)) error {
	q.Del("limit")
	q.Del("cursor")
	reconnect := false
	backoff := time.Second
	for {
		if ctx.Err() != nil {
			return nil
		}
		response, err := api.Stream(ctx, resource+"/watch", q)
		if err == nil {
			result := readWatch(response, reconnect, handle)
			if result.sawSnapshot {
				backoff = time.Second
			}
			if result.done || ctx.Err() != nil {
				return nil
			}
			if result.outputErr != nil {
				return result.outputErr
			}
			err = result.readErr
			if err == nil {
				err = errors.New("Watch connection closed")
			}
		}
		retry := backoff
		var remote *client.Error
		if errors.As(err, &remote) {
			if remote.ExitCode() != 1 {
				return err
			}
			if remote.RetryAfter >= 120*time.Second {
				return err
			}
			if remote.RetryAfter > retry {
				retry = remote.RetryAfter
			}
		}
		fmt.Fprintln(stderr, "ab: watch disconnected; reconnecting:", err)
		reconnect = true
		timer := time.NewTimer(retry)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil
		case <-timer.C:
		}
		if backoff < 30*time.Second {
			backoff *= 2
			if backoff > 30*time.Second {
				backoff = 30 * time.Second
			}
		}
	}
}

type watchRead struct {
	sawSnapshot bool
	done        bool
	readErr     error
	outputErr   error
}

func readWatch(response *http.Response, reconnect bool, handle func(line []byte, reconnect bool) (bool, error)) watchRead {
	defer response.Body.Close()
	result := watchRead{}
	scanner := bufio.NewScanner(response.Body)
	scanner.Buffer(make([]byte, 64<<10), client.MaxResponseBytes)
	for scanner.Scan() {
		line := bytes.TrimSpace(scanner.Bytes())
		if len(line) == 0 {
			continue
		}
		done, err := handle(line, reconnect && !result.sawSnapshot)
		var frame errWatchFrame
		if errors.As(err, &frame) {
			result.readErr = frame.error
			return result
		}
		result.sawSnapshot = true
		if err != nil {
			result.outputErr = err
			return result
		}
		if done {
			result.done = true
			return result
		}
	}
	result.readErr = scanner.Err()
	return result
}
