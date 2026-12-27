// Demos Network Node Launcher (Windows launcher).
// Downloads the latest demos-install.bat from GitHub, checks it against SHA256SUMS and the
// publisher's SSH signature (with Windows' own ssh-keygen), then runs it in this window.
// Nothing is run unless both checks pass. Build: see ../build-apps.sh
package main

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// Set at build time from the repository's demos-update (see build-apps.sh)
var (
	repo   = "@REPO@"
	branch = "@BRANCH@"
	signer = "@SIGNER@"
)

// Fixed addresses; only a test build changes them (go build -ldflags "-X main.apiBase=...")
var (
	apiBase = "https://api.github.com/repos/"
	rawBase = "https://raw.githubusercontent.com/"
)

const (
	exeInRepo    = "apps/Demos-Network-Node-Launcher-Windows.exe"
	updatedMark  = "DEMOS_LAUNCHER_UPDATED"
	selfTestFlag = "--self-test"
)

var client = &http.Client{Timeout: 60 * time.Second}

func wait() {
	fmt.Print("\n  Press Enter to close...")
	bufio.NewReader(os.Stdin).ReadString('\n')
}

func fail(format string, a ...any) {
	fmt.Printf("\n  X "+format+"\n", a...)
	wait()
	os.Exit(1)
}

func get(address string, accept string) ([]byte, error) {
	req, err := http.NewRequest("GET", address, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "demos-node-launcher")
	if accept != "" {
		req.Header.Set("Accept", accept)
	}
	var last error
	for i := 0; i < 3; i++ {
		resp, err := client.Do(req)
		if err == nil {
			body, rerr := io.ReadAll(resp.Body)
			resp.Body.Close()
			if resp.StatusCode == 200 && rerr == nil {
				return body, nil
			}
			last = fmt.Errorf("HTTP %d", resp.StatusCode)
		} else {
			// Go's error text includes the full address: keep only the cause
			var ue *url.Error
			if errors.As(err, &ue) {
				last = ue.Err
			} else {
				last = err
			}
		}
		time.Sleep(2 * time.Second)
	}
	return nil, last
}

func sumFor(sums, name string) string {
	for _, line := range strings.Split(sums, "\n") {
		if f := strings.Fields(line); len(f) == 2 && f[1] == name {
			return f[0]
		}
	}
	return ""
}

func hashOf(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// selfUpdate replaces this program when the verified list has a newer one, then runs the new copy in
// this window. It never goes back to an older release, and if anything fails this copy carries on.
func selfUpdate(sums, base string) {
	if os.Getenv(updatedMark) != "" {
		return
	}
	exe, err := os.Executable()
	if err != nil {
		return
	}
	m := regexp.MustCompile(`(?m)^# serial ([0-9]+)`).FindStringSubmatch(sums)
	home, err := os.UserHomeDir()
	if m == nil || err != nil {
		return
	}
	serial, _ := strconv.ParseInt(m[1], 10, 64)
	state := filepath.Join(home, ".demos-launcher-serial")
	if b, err := os.ReadFile(state); err == nil {
		if last, _ := strconv.ParseInt(strings.TrimSpace(string(b)), 10, 64); serial < last {
			return
		}
	}
	os.WriteFile(state, []byte(m[1]+"\n"), 0o600)
	want := sumFor(sums, exeInRepo)
	cur, err := os.ReadFile(exe)
	if want == "" || err != nil || hashOf(cur) == want {
		return
	}
	b, err := get(base+exeInRepo, "")
	if err != nil || hashOf(b) != want {
		return
	}
	next, old := exe+".new.exe", exe+".old"
	if os.WriteFile(next, b, 0o755) != nil {
		return
	}
	defer os.Remove(next)
	if out, err := exec.Command(next, selfTestFlag).Output(); err != nil || strings.TrimSpace(string(out)) != "OK" {
		return
	}
	os.Remove(old)
	if os.Rename(exe, old) != nil { // Windows allows renaming a running program, not overwriting it
		return
	}
	if os.Rename(next, exe) != nil {
		os.Rename(old, exe)
		return
	}
	fmt.Println("  Updating the launcher...")
	run := exec.Command(exe)
	run.Stdin, run.Stdout, run.Stderr = os.Stdin, os.Stdout, os.Stderr
	run.Env = append(os.Environ(), updatedMark+"=1")
	if err := run.Start(); err != nil {
		os.Rename(exe, next)
		os.Rename(old, exe)
		return
	}
	if err := run.Wait(); err != nil {
		os.Exit(1)
	}
	os.Exit(0)
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == selfTestFlag {
		fmt.Println("OK")
		return
	}
	if exe, err := os.Executable(); err == nil && os.Getenv(updatedMark) == "" {
		os.Remove(exe + ".old") // left by the last update
	}
	fmt.Printf("\n  Demos Network Node Launcher (community tool, not made by the Demos team)\n  Getting the latest installer ...\n")

	// Pin one commit so all three files come from the same version
	ref := branch
	if b, err := get(apiBase+repo+"/commits/"+branch, "application/vnd.github.sha"); err == nil {
		if s := strings.TrimSpace(string(b)); regexp.MustCompile(`^[0-9a-f]{40}$`).MatchString(s) {
			ref = s
		}
	}
	base := rawBase + repo + "/" + ref + "/"

	dir, err := os.MkdirTemp("", "demos-installer-")
	if err != nil {
		fail("Couldn't create a temporary folder: %v", err)
	}
	defer os.RemoveAll(dir)

	files := map[string][]byte{}
	for _, f := range []string{"demos-install.bat", "SHA256SUMS", "SHA256SUMS.sig"} {
		b, err := get(base+f, "")
		if err != nil {
			fail("Couldn't download %s (%v). Check your internet connection.", f, err)
		}
		files[f] = b
		if err := os.WriteFile(filepath.Join(dir, f), b, 0o600); err != nil {
			fail("Couldn't save %s: %v", f, err)
		}
	}

	// Signature: Windows' OpenSSH ssh-keygen (the installer needs OpenSSH anyway)
	keygen, err := exec.LookPath("ssh-keygen")
	if err != nil {
		fail("ssh-keygen is missing. Install it: Settings > Apps > Optional features > OpenSSH Client.")
	}
	allowed := filepath.Join(dir, "allowed_signers")
	os.WriteFile(allowed, []byte("demos-tools "+signer+"\n"), 0o600)
	cmd := exec.Command(keygen, "-Y", "verify", "-f", allowed, "-I", "demos-tools", "-n", "demos-tools",
		"-s", filepath.Join(dir, "SHA256SUMS.sig"))
	cmd.Stdin = bytes.NewReader(files["SHA256SUMS"])
	if out, err := cmd.CombinedOutput(); err != nil {
		fail("SIGNATURE CHECK FAILED: the files on GitHub were not signed by the expected key. Nothing was run.\n    (%s)", strings.TrimSpace(string(out)))
	}

	selfUpdate(string(files["SHA256SUMS"]), base)

	// Checksum of the installer itself
	want := ""
	for _, line := range strings.Split(string(files["SHA256SUMS"]), "\n") {
		if fields := strings.Fields(line); len(fields) == 2 && fields[1] == "demos-install.bat" {
			want = fields[0]
		}
	}
	sum := sha256.Sum256(files["demos-install.bat"])
	if want == "" || want != hex.EncodeToString(sum[:]) {
		fail("CHECKSUM FAILED for demos-install.bat. Nothing was run.")
	}
	short := ref
	if len(short) > 12 {
		short = short[:12]
	}
	fmt.Printf("  OK Signature checked (version %s)\n", short)

	fleetAutoUpdate(string(files["SHA256SUMS"]))

	// Run it in this same window; --window tells it not to open another one
	bat := filepath.Join(dir, "demos-install.bat")
	run := exec.Command("cmd.exe", "/c", "call", bat, "--window")
	run.Stdin, run.Stdout, run.Stderr = os.Stdin, os.Stdout, os.Stderr
	run.Dir = dir
	_ = run.Run()
	wait()
}

// ---- On start: if GitHub has a newer version than the one last rolled out to your fleet
// (the nodes in %USERPROFILE%\demos-fleet\fleet.conf), update every node now. Each node's user may
// run "demos-update --quiet" without a password (demos-update sets that up), so nothing is asked.

type fleetNode struct{ name, ip, user, port string }

func readFleet(path string) []fleetNode {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	defUser, defPort := "user", "22"
	var nodes []fleetNode
	var cur *fleetNode
	section := ""
	flush := func() {
		if cur != nil && cur.ip != "" {
			nodes = append(nodes, *cur)
		}
		cur = nil
	}
	for _, raw := range strings.Split(string(data), "\n") {
		line := strings.TrimSpace(raw)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			flush()
			section = strings.TrimSpace(line[1 : len(line)-1])
			if section != "fleet" {
				cur = &fleetNode{name: section}
			}
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k, v = strings.TrimSpace(k), strings.TrimSpace(v)
		if section == "fleet" {
			if k == "node_user" && v != "" {
				defUser = v
			}
			if k == "ssh_port" && v != "" {
				defPort = v
			}
		} else if cur != nil {
			switch k {
			case "ip":
				cur.ip = v
			case "node_user":
				cur.user = v
			case "ssh_port":
				cur.port = v
			}
		}
	}
	flush()
	for i := range nodes {
		if nodes[i].user == "" {
			nodes[i].user = defUser
		}
		if nodes[i].port == "" {
			nodes[i].port = defPort
		}
	}
	return nodes
}

const remoteUpdate = `U=/usr/local/sbin/demos-update; ` +
	`if [ ! -x $U ]; then echo NOUPDATER; ` +
	`elif [ "$(id -u)" = 0 ]; then $U --quiet >/dev/null 2>&1 && echo UPDATED || echo FAILED; ` +
	`elif E=$(sudo -n $U --quiet 2>&1 >/dev/null); then echo UPDATED; ` +
	`else case "$E" in *password*) echo NEEDPW ;; *) echo FAILED ;; esac; fi`

func fleetAutoUpdate(sums string) {
	home, err := os.UserHomeDir()
	if err != nil {
		return
	}
	dir := filepath.Join(home, "demos-fleet")
	nodes := readFleet(filepath.Join(dir, "fleet.conf"))
	if len(nodes) == 0 {
		return
	}
	m := regexp.MustCompile(`(?m)^# serial ([0-9]+) \(([^)]*)\)`).FindStringSubmatch(sums)
	if m == nil {
		return
	}
	serial, _ := strconv.ParseInt(m[1], 10, 64)
	when := m[2]

	// .rollout: one line per node, "name serial-installed"
	statePath := filepath.Join(dir, ".rollout")
	state := map[string]int64{}
	if b, err := os.ReadFile(statePath); err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			if f := strings.Fields(line); len(f) == 2 {
				v, _ := strconv.ParseInt(f[1], 10, 64)
				state[f[0]] = v
			}
		}
	}
	var todo []fleetNode
	for _, n := range nodes {
		if state[n.name] < serial {
			todo = append(todo, n)
		}
	}
	if len(todo) == 0 {
		fmt.Printf("  OK Fleet: your %d node(s) have the latest tools (published %s)\n", len(nodes), when)
		return
	}
	ssh, err := exec.LookPath("ssh")
	if err != nil {
		return
	}
	fmt.Printf("\n  New version on GitHub (published %s): updating %d of your %d fleet node(s)\n", when, len(todo), len(nodes))
	failed := false
	for _, n := range todo {
		cmd := exec.Command(ssh, "-n", "-p", n.port, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
			"-o", "StrictHostKeyChecking=accept-new", n.user+"@"+n.ip, remoteUpdate)
		out, err := cmd.Output()
		res := strings.TrimSpace(string(out))
		if err != nil && res == "" {
			res = "UNREACHABLE"
		}
		switch res {
		case "UPDATED":
			fmt.Printf("  OK %s (%s): up to date\n", n.name, n.ip)
			state[n.name] = serial
		case "NEEDPW":
			fmt.Printf("  !  %s (%s): asks for a password. It stops asking after its next daily check;\n      or update it now with 'Check for updates'.\n", n.name, n.ip)
			failed = true
		case "NOUPDATER":
			fmt.Printf("  !  %s (%s): has no demos-update yet. Choose 'Check for updates', then 'One node', for it once.\n", n.name, n.ip)
			failed = true
		case "UNREACHABLE":
			fmt.Printf("  !  %s (%s): couldn't log in as %s (offline, wrong user or port, or your IP is blocked).\n", n.name, n.ip, n.user)
			failed = true
		default:
			fmt.Printf("  !  %s (%s): the update didn't finish. Check it with 'Check for updates'.\n", n.name, n.ip)
			failed = true
		}
	}
	var sb strings.Builder
	for name, v := range state {
		fmt.Fprintf(&sb, "%s %d\n", name, v)
	}
	os.WriteFile(statePath, []byte(sb.String()), 0o600)
	if !failed {
		fmt.Println("  OK Fleet updated")
	} else {
		fmt.Println("  Nodes that didn't update are tried again the next time you open the launcher.")
	}
}
