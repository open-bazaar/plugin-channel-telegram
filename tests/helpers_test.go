package telegram_test

import (
	"crypto/rand"
	"encoding/hex"
	"testing"

	"github.com/open-bazaar/test-bazaar-plugin/fixtures"
	"github.com/open-bazaar/test-bazaar-plugin/pkg/bcnacceptance"
)

func randomMarker(t *testing.T) string {
	t.Helper()
	var b [6]byte
	if _, err := rand.Read(b[:]); err != nil {
		t.Fatal(err)
	}
	return "e2e-" + hex.EncodeToString(b[:])
}

type auditEvent = bcnacceptance.AuditEvent
type reviewConversation = bcnacceptance.ReviewConversation
type runningBCN = bcnacceptance.RunningBCN
type receiptOverrides = bcnacceptance.ReceiptOverrides

func resolveBCNBin(t *testing.T) string {
	t.Helper()
	p, err := bcnacceptance.ResolveBCNBin("")
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func packagePluginDir(t *testing.T, rootDir, outZip string) []string {
	t.Helper()
	files, err := bcnacceptance.PackagePluginDir(rootDir, outZip)
	if err != nil {
		t.Fatal(err)
	}
	return files
}

func packageFixtureHarness(t *testing.T, outZip string) {
	t.Helper()
	if _, err := bcnacceptance.PackageEmbedFS(fixtures.FS, "harness", outZip); err != nil {
		t.Fatal(err)
	}
}

func runBCN(t *testing.T, bcnBin, homeDir string, extraEnv map[string]string, args ...string) string {
	t.Helper()
	out, err := bcnacceptance.RunBCN(bcnBin, homeDir, extraEnv, args...)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func installPluginZip(t *testing.T, bcnBin, homeDir, zipPath string) {
	t.Helper()
	if _, err := bcnacceptance.InstallPluginZip(bcnBin, homeDir, zipPath); err != nil {
		t.Fatal(err)
	}
}

func patchReceiptOverrides(t *testing.T, homeDir, pluginID string, ov receiptOverrides) {
	t.Helper()
	if err := bcnacceptance.PatchReceiptOverrides(homeDir, pluginID, ov); err != nil {
		t.Fatal(err)
	}
}

func startBCNNode(t *testing.T, bcnBin, homeDir string, extraEnv map[string]string, logPath string) *runningBCN {
	t.Helper()
	n, err := bcnacceptance.StartBCNNode(bcnBin, homeDir, extraEnv, logPath)
	if err != nil {
		t.Fatal(err)
	}
	return n
}

func artifactDir(t *testing.T, subdir string) string {
	t.Helper()
	dir, err := bcnacceptance.ArtifactDir("", subdir)
	if err != nil {
		t.Fatal(err)
	}
	return dir
}

func copyFixtureAttachment(t *testing.T, homeDir, agentID string) []byte {
	t.Helper()
	raw, err := bcnacceptance.CopyFixtureAttachment(fixtures.FS, homeDir, agentID)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func writeTelegramConfig(t *testing.T, homeDir, agentID, apiBase, token, tokenEnv string, pollTimeoutSec int) {
	t.Helper()
	opts := map[string]any{}
	if apiBase != "" {
		opts["apiBase"] = apiBase
	}
	if token != "" {
		opts["token"] = token
	}
	if tokenEnv != "" {
		opts["tokenEnv"] = tokenEnv
	}
	if pollTimeoutSec > 0 {
		opts["pollTimeoutSec"] = pollTimeoutSec
	}
	if err := bcnacceptance.WriteChannelNodeConfig(homeDir, agentID, "Telegram Test", "channel-telegram", opts); err != nil {
		t.Fatal(err)
	}
}
