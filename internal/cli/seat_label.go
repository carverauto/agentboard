package cli

import (
	"fmt"
	"io"
	"os/exec"
	"regexp"
	"strings"
)

var githubPRURL = regexp.MustCompile(`^https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/[1-9][0-9]*$`)

// labelSeatPR marks a linked PR with seat:<agent-id> through the seat's own gh
// login, creating the label when the repository lacks it. The server's GitHub
// hook routes CI failures by this label first. It is best effort: the board's
// PR link is the fallback route, so a missing gh or permission only warns.
func labelSeatPR(stderr io.Writer, agentID, prURL string) {
	match := githubPRURL.FindStringSubmatch(prURL)
	if match == nil || agentID == "" {
		return
	}
	label := "seat:" + agentID
	if _, err := exec.LookPath("gh"); err != nil {
		fmt.Fprintf(stderr, "warning: gh not found; %s is not labelled %s\n", prURL, label)
		return
	}
	out, err := exec.Command("gh", "label", "create", label, "--repo", match[1],
		"--color", "5319e7", "--description", "Agentboard seat that owns this PR").CombinedOutput()
	if err != nil && !strings.Contains(string(out), "already exists") {
		fmt.Fprintf(stderr, "warning: could not create label %s in %s: %s\n", label, match[1], strings.TrimSpace(string(out)))
		return
	}
	if out, err := exec.Command("gh", "pr", "edit", prURL, "--add-label", label).CombinedOutput(); err != nil {
		fmt.Fprintf(stderr, "warning: could not label %s with %s: %s\n", prURL, label, strings.TrimSpace(string(out)))
	}
}
