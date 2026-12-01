package telegram_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/open-bazaar/test-bazaar-plugin/pkg/bcnacceptance"
)

const (
	telegramAPIBase = "https://api.telegram.org"
	liveWaitTimeout = 180 * time.Second
)

type tgBot struct {
	client *http.Client
	token  string
}

func newTGBot(token string) *tgBot {
	return &tgBot{
		client: &http.Client{Timeout: 45 * time.Second},
		token:  token,
	}
}

func (b *tgBot) call(ctx context.Context, method string, params map[string]any) (json.RawMessage, error) {
	bodyBytes, err := json.Marshal(params)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, telegramAPIBase+"/bot"+b.token+"/"+method, bytes.NewReader(bodyBytes))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := b.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	var env struct {
		OK          bool            `json:"ok"`
		Result      json.RawMessage `json:"result"`
		Description string          `json:"description"`
		ErrorCode   int             `json:"error_code"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&env); err != nil {
		return nil, err
	}
	if !env.OK {
		return nil, fmt.Errorf("telegram %s failed (%d): %s", method, env.ErrorCode, env.Description)
	}
	return env.Result, nil
}

func (b *tgBot) sendDocument(ctx context.Context, chatID, topicID int64, caption, filename string, data []byte) (map[string]any, error) {
	var buf bytes.Buffer
	mw := multipart.NewWriter(&buf)
	_ = mw.WriteField("chat_id", strconv.FormatInt(chatID, 10))
	if topicID > 0 {
		_ = mw.WriteField("message_thread_id", strconv.FormatInt(topicID, 10))
	}
	if caption != "" {
		_ = mw.WriteField("caption", caption)
	}
	fw, err := mw.CreateFormFile("document", filename)
	if err != nil {
		return nil, err
	}
	if _, err := fw.Write(data); err != nil {
		return nil, err
	}
	if err := mw.Close(); err != nil {
		return nil, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, telegramAPIBase+"/bot"+b.token+"/sendDocument", &buf)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", mw.FormDataContentType())
	resp, err := b.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	var env struct {
		OK          bool           `json:"ok"`
		Result      map[string]any `json:"result"`
		Description string         `json:"description"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&env); err != nil {
		return nil, err
	}
	if !env.OK {
		return nil, fmt.Errorf("sendDocument failed: %s", env.Description)
	}
	return env.Result, nil
}

func (b *tgBot) download(ctx context.Context, fileID string) ([]byte, error) {
	raw, err := b.call(ctx, "getFile", map[string]any{"file_id": fileID})
	if err != nil {
		return nil, err
	}
	var f struct {
		FilePath string `json:"file_path"`
	}
	if err := json.Unmarshal(raw, &f); err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, telegramAPIBase+"/file/bot"+b.token+"/"+f.FilePath, nil)
	if err != nil {
		return nil, err
	}
	resp, err := b.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("download status %d", resp.StatusCode)
	}
	return io.ReadAll(resp.Body)
}

type tgInbox struct {
	bot      *tgBot
	offset   int64
	hasOff   bool
	messages []map[string]any
}

func (in *tgInbox) skipBacklog(ctx context.Context) error {
	raw, err := in.bot.call(ctx, "getUpdates", map[string]any{"offset": -1, "timeout": 0})
	if err != nil {
		return err
	}
	var updates []struct {
		UpdateID int64 `json:"update_id"`
	}
	if err := json.Unmarshal(raw, &updates); err != nil {
		return err
	}
	if len(updates) > 0 {
		in.offset = updates[len(updates)-1].UpdateID + 1
		in.hasOff = true
	}
	return nil
}

func (in *tgInbox) wait(t *testing.T, match func(map[string]any) bool) map[string]any {
	t.Helper()
	deadline := time.Now().Add(liveWaitTimeout)
	for time.Now().Before(deadline) {
		for _, m := range in.messages {
			if match(m) {
				return m
			}
		}
		params := map[string]any{
			"timeout":         15,
			"allowed_updates": []string{"message"},
		}
		if in.hasOff {
			params["offset"] = in.offset
		}
		ctx, cancel := context.WithTimeout(context.Background(), 25*time.Second)
		raw, err := in.bot.call(ctx, "getUpdates", params)
		cancel()
		if err != nil {
			time.Sleep(1 * time.Second)
			continue
		}
		var updates []struct {
			UpdateID int64          `json:"update_id"`
			Message  map[string]any `json:"message"`
		}
		if err := json.Unmarshal(raw, &updates); err != nil {
			continue
		}
		for _, u := range updates {
			in.offset = u.UpdateID + 1
			in.hasOff = true
			if u.Message != nil {
				in.messages = append(in.messages, u.Message)
			}
		}
	}
	t.Fatalf("timed out waiting for matching Telegram message (seen %d messages)", len(in.messages))
	return nil
}

func flattenRich(v any) string {
	switch val := v.(type) {
	case string:
		return val
	case []any:
		var sb strings.Builder
		for _, item := range val {
			sb.WriteString(flattenRich(item))
		}
		return sb.String()
	case map[string]any:
		var sb strings.Builder
		for k, item := range val {
			if k == "type" {
				continue
			}
			sb.WriteString(flattenRich(item))
		}
		return sb.String()
	default:
		return ""
	}
}

func visibleTelegramText(msg map[string]any) string {
	if rm, ok := msg["rich_message"].(map[string]any); ok {
		if blocks, ok := rm["blocks"].([]any); ok {
			parts := make([]string, 0, len(blocks))
			for _, b := range blocks {
				parts = append(parts, flattenRich(b))
			}
			return strings.TrimSpace(strings.Join(parts, "\n"))
		}
	}
	if txt, ok := msg["text"].(string); ok {
		return strings.TrimSpace(txt)
	}
	return ""
}

func mapInt64(m map[string]any, key string) int64 {
	if m == nil {
		return 0
	}
	if f, ok := m[key].(float64); ok {
		return int64(f)
	}
	return 0
}

func nestedMap(m map[string]any, key string) map[string]any {
	if m == nil {
		return nil
	}
	sub, _ := m[key].(map[string]any)
	return sub
}

func randomMarker() string {
	return "e2e-" + bcnacceptance.RandomHex(6)
}

func TestLiveTelegramE2E(t *testing.T) {
	testedToken := strings.TrimSpace(os.Getenv("TELEGRAM_TEST_BOT_TOKEN"))
	driverToken := strings.TrimSpace(os.Getenv("TELEGRAM_DRIVER_BOT_TOKEN"))
	chatStr := strings.TrimSpace(os.Getenv("TELEGRAM_TEST_CHAT_ID"))
	topicStr := strings.TrimSpace(os.Getenv("TELEGRAM_TEST_TOPIC_ID"))
	if testedToken == "" || driverToken == "" || chatStr == "" || topicStr == "" {
		if os.Getenv("BCN_REQUIRE_LIVE_E2E") == "1" {
			t.Fatal("missing required TELEGRAM_TEST_BOT_TOKEN / TELEGRAM_DRIVER_BOT_TOKEN / TELEGRAM_TEST_CHAT_ID / TELEGRAM_TEST_TOPIC_ID")
		}
		t.Skip("live Telegram E2E secrets/vars not configured")
	}
	chatID, err := strconv.ParseInt(chatStr, 10, 64)
	if err != nil {
		t.Fatalf("invalid TELEGRAM_TEST_CHAT_ID: %v", err)
	}
	topicID, err := strconv.ParseInt(topicStr, 10, 64)
	if err != nil {
		t.Fatalf("invalid TELEGRAM_TEST_TOPIC_ID: %v", err)
	}

	bcnBin, err := bcnacceptance.ResolveBCNBin("")
	if err != nil {
		t.Fatalf("resolve bcn binary: %v", err)
	}
	pluginDir := strings.TrimSpace(os.Getenv("BCN_CHANNEL_PLUGIN_DIR"))
	if pluginDir == "" {
		pluginDir = ".."
	}
	fixtureHarnessDir := strings.TrimSpace(os.Getenv("BCN_FIXTURE_HARNESS_DIR"))
	if fixtureHarnessDir == "" {
		t.Fatal("BCN_FIXTURE_HARNESS_DIR is required (run via open-bazaar/test-bazaar-plugin/channel)")
	}

	skip := bcnacceptance.ParseCSVSet(os.Getenv("BCN_SKIP_SCENARIOS"))
	for _, opening := range []string{"topic", "group"} {
		if skip["opening="+opening] || skip[opening] {
			t.Logf("[SKIP] telegram opening=%s disabled via BCN_SKIP_SCENARIOS", opening)
			continue
		}
		t.Run("opening="+opening, func(t *testing.T) {
			runLiveTelegramScenario(t, bcnBin, pluginDir, fixtureHarnessDir, testedToken, driverToken, chatID, topicID, opening)
		})
	}
}

func runLiveTelegramScenario(t *testing.T, bcnBin, pluginDir, fixtureHarnessDir, testedToken, driverToken string, chatID, topicID int64, opening string) {
	artDir, err := bcnacceptance.ArtifactDir("", "telegram-"+opening)
	if err != nil {
		t.Fatalf("artifact dir: %v", err)
	}
	tmp := t.TempDir()
	homeDir := filepath.Join(tmp, "home")
	const agentID = "telegram-test"

	tgZip := filepath.Join(tmp, "telegram.zip")
	harnessZip := filepath.Join(tmp, "e2e-harness.zip")
	if _, err := bcnacceptance.PackagePluginDir(pluginDir, tgZip); err != nil {
		t.Fatalf("package telegram plugin: %v", err)
	}
	if _, err := bcnacceptance.PackagePluginDir(fixtureHarnessDir, harnessZip); err != nil {
		t.Fatalf("package fixture harness: %v", err)
	}
	for _, z := range []string{tgZip, harnessZip} {
		if _, err := bcnacceptance.InstallPluginZip(bcnBin, homeDir, z); err != nil {
			t.Fatalf("install %s: %v", filepath.Base(z), err)
		}
	}

	expectedAttachment, err := os.ReadFile(filepath.Join(fixtureHarnessDir, "attachment.txt"))
	if err != nil {
		t.Fatalf("read fixture attachment.txt: %v", err)
	}
	wsDir := filepath.Join(homeDir, "workspaces", agentID)
	if err := os.MkdirAll(wsDir, 0o700); err != nil {
		t.Fatalf("mkdir workspace: %v", err)
	}
	if err := os.WriteFile(filepath.Join(wsDir, "attachment.txt"), expectedAttachment, 0o600); err != nil {
		t.Fatalf("write workspace attachment.txt: %v", err)
	}

	tested := newTGBot(testedToken)
	driver := newTGBot(driverToken)
	meRaw, err := tested.call(context.Background(), "getMe", map[string]any{})
	if err != nil {
		t.Fatalf("tested getMe: %v", err)
	}
	var testedMe struct {
		ID       int64  `json:"id"`
		Username string `json:"username"`
	}
	if err := json.Unmarshal(meRaw, &testedMe); err != nil {
		t.Fatalf("decode tested getMe: %v", err)
	}
	mention := "@" + testedMe.Username
	topicThread := fmt.Sprintf("telegram:%d:%d:%d", testedMe.ID, chatID, topicID)
	groupThread := fmt.Sprintf("telegram:%d:%d:0", testedMe.ID, chatID)

	inbox := &tgInbox{bot: driver}
	if err := inbox.skipBacklog(context.Background()); err != nil {
		t.Fatalf("driver skipBacklog: %v", err)
	}

	driverSent := map[int64][]int64{}
	testedSent := map[int64][]int64{}
	var activeNode *bcnacceptance.RunningBCN

	recordTestedMsg := func(msg map[string]any) {
		c := nestedMap(msg, "chat")
		cid := mapInt64(c, "id")
		mid := mapInt64(msg, "message_id")
		if cid != 0 && mid != 0 {
			testedSent[cid] = append(testedSent[cid], mid)
		}
	}

	t.Cleanup(func() {
		if activeNode != nil {
			activeNode.DumpEventsToFile(filepath.Join(artDir, "audit-final.jsonl"))
			_ = activeNode.Stop()
		}
		for cid, mids := range driverSent {
			if len(mids) > 0 {
				_, _ = driver.call(context.Background(), "deleteMessages", map[string]any{"chat_id": cid, "message_ids": mids})
			}
		}
		for cid, mids := range testedSent {
			if len(mids) > 0 {
				_, _ = tested.call(context.Background(), "deleteMessages", map[string]any{"chat_id": cid, "message_ids": mids})
			}
		}
	})

	post := func(text string, to any, replyTo int64) map[string]any {
		t.Helper()
		params := map[string]any{"chat_id": to, "text": text}
		if cid, ok := to.(int64); ok && cid == chatID {
			params["message_thread_id"] = topicID
		}
		if replyTo != 0 {
			params["reply_parameters"] = map[string]any{"message_id": replyTo}
		}
		raw, err := driver.call(context.Background(), "sendMessage", params)
		if err != nil {
			t.Fatalf("driver sendMessage: %v", err)
		}
		var msg map[string]any
		if err := json.Unmarshal(raw, &msg); err != nil {
			t.Fatalf("decode sendMessage: %v", err)
		}
		cid := mapInt64(nestedMap(msg, "chat"), "id")
		mid := mapInt64(msg, "message_id")
		if cid != 0 && mid != 0 {
			driverSent[cid] = append(driverSent[cid], mid)
		}
		return msg
	}

	inTopic := func(msg map[string]any) bool {
		return mapInt64(nestedMap(msg, "from"), "id") == testedMe.ID &&
			mapInt64(nestedMap(msg, "chat"), "id") == chatID &&
			mapInt64(msg, "message_thread_id") == topicID
	}
	inDM := func(msg map[string]any) bool {
		chat := nestedMap(msg, "chat")
		typ, _ := chat["type"].(string)
		return mapInt64(nestedMap(msg, "from"), "id") == testedMe.ID && typ == "private"
	}

	// Start with token_env first (matching 0.3 config-filesystem).
	if err := bcnacceptance.WriteChannelNodeConfig(homeDir, agentID, "Telegram Test", "telegram", map[string]any{
		"token_env": "TELEGRAM_TEST_BOT_TOKEN",
	}); err != nil {
		t.Fatalf("write config: %v", err)
	}
	activeNode, err = bcnacceptance.StartBCNNode(bcnBin, homeDir, map[string]string{
		"TELEGRAM_TEST_BOT_TOKEN": testedToken,
	}, filepath.Join(artDir, "node-env.log"))
	if err != nil {
		t.Fatalf("start bcn: %v", err)
	}

	// 1. Wait for channel.connection.connected + verify identity.
	connEv, err := activeNode.WaitEvent(liveWaitTimeout, 0, func(ev bcnacceptance.AuditEvent) bool {
		return ev.Name == "channel.connection.connected"
	})
	if err != nil {
		t.Fatalf("wait channel.connection.connected: %v\n%s", err, activeNode.LogText())
	}
	ident := nestedMap(connEv.Payload, "identity")
	if fmt.Sprint(ident["id"]) != strconv.FormatInt(testedMe.ID, 10) {
		t.Fatalf("connected identity.id = %v, want %d", ident["id"], testedMe.ID)
	}

	// 2. Force long-poll conflict -> channel.connection.failed -> recovery connected.
	beforeConflict := activeNode.EventCount()
	conflictDeadline := time.Now().Add(liveWaitTimeout)
	var failedIdx int
	var failedEv bcnacceptance.AuditEvent
	for found := false; !found; {
		if time.Now().After(conflictDeadline) {
			t.Fatalf("timed out waiting for channel.connection.failed after getUpdates conflict\n%s", activeNode.LogText())
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		_, _ = tested.call(ctx, "getUpdates", map[string]any{"timeout": 10})
		cancel()
		evs := activeNode.Events()
		for i := beforeConflict; i < len(evs); i++ {
			if evs[i].Name == "channel.connection.failed" {
				failedIdx = i + 1
				failedEv = evs[i]
				found = true
				break
			}
		}
	}
	if retryMs, _ := failedEv.Payload["retry_in_ms"].(float64); retryMs <= 0 {
		t.Fatalf("channel.connection.failed retry_in_ms = %v, want > 0", failedEv.Payload["retry_in_ms"])
	}
	if failedEv.Error == nil || fmt.Sprint(failedEv.Error["kind"]) == "" {
		t.Fatalf("channel.connection.failed missing error.kind: %+v", failedEv.Error)
	}
	if _, err := activeNode.WaitEvent(liveWaitTimeout, failedIdx, func(ev bcnacceptance.AuditEvent) bool {
		return ev.Name == "channel.connection.connected"
	}); err != nil {
		t.Fatalf("wait channel.connection.connected recovery: %v\n%s", err, activeNode.LogText())
	}

	// 3. Opening review gate + reply.
	marker := randomMarker()
	var asked map[string]any
	if opening == "group" {
		raw, err := driver.call(context.Background(), "sendMessage", map[string]any{
			"chat_id": chatID,
			"text":    fmt.Sprintf("%s %s reply", mention, marker),
		})
		if err != nil {
			t.Fatalf("driver group sendMessage: %v", err)
		}
		_ = json.Unmarshal(raw, &asked)
		driverSent[chatID] = append(driverSent[chatID], mapInt64(asked, "message_id"))
	} else {
		asked = post(fmt.Sprintf("%s %s reply", mention, marker), chatID, 0)
	}
	wantProviderThread := topicThread
	if opening == "group" {
		wantProviderThread = groupThread
	}
	recvEv, err := activeNode.WaitEvent(liveWaitTimeout, 0, func(ev bcnacceptance.AuditEvent) bool {
		if ev.Name != "channel.received" {
			return false
		}
		tgt := nestedMap(ev.Payload, "target")
		return tgt != nil && fmt.Sprint(tgt["thread_id"]) == wantProviderThread
	})
	if err != nil {
		t.Fatalf("wait channel.received for %s: %v", wantProviderThread, err)
	}
	if opening == "topic" {
		sawGroup := false
		for _, ev := range activeNode.Events() {
			if ev.Name == "channel.received" {
				tgt := nestedMap(ev.Payload, "target")
				if tgt != nil && fmt.Sprint(tgt["thread_id"]) == groupThread {
					sawGroup = true
					break
				}
			}
		}
		if !sawGroup {
			t.Fatalf("topic opening did not synthesize group review thread %s", groupThread)
		}
	}
	threadID := recvEv.Str("thread_id")
	if _, err := bcnacceptance.RunBCN(bcnBin, homeDir, nil, "agent", "review", "approve", threadID); err != nil {
		t.Fatalf("bcn agent review approve %s: %v", threadID, err)
	}
	ans := inbox.wait(t, func(msg map[string]any) bool {
		return mapInt64(nestedMap(msg, "from"), "id") == testedMe.ID &&
			mapInt64(nestedMap(msg, "chat"), "id") == chatID &&
			visibleTelegramText(msg) == marker+" reply"
	})
	recordTestedMsg(ans)
	if mapInt64(nestedMap(ans, "reply_to_message"), "message_id") != mapInt64(asked, "message_id") {
		t.Fatalf("reply did not reference asked message %d", mapInt64(asked, "message_id"))
	}

	// 4. Quoted message backfill.
	qMarker := randomMarker()
	var orig map[string]any
	if opening == "group" {
		raw, err := tested.call(context.Background(), "sendMessage", map[string]any{
			"chat_id":           chatID,
			"message_thread_id": topicID,
			"text":              qMarker + " original",
		})
		if err != nil {
			t.Fatalf("tested original sendMessage: %v", err)
		}
		_ = json.Unmarshal(raw, &orig)
		recordTestedMsg(orig)
	} else {
		orig = post(qMarker+" original", chatID, 0)
	}
	post(fmt.Sprintf("%s %s quote", mention, qMarker), chatID, mapInt64(orig, "message_id"))
	qAns := inbox.wait(t, func(msg map[string]any) bool {
		return inTopic(msg) && visibleTelegramText(msg) == qMarker+" original"
	})
	recordTestedMsg(qAns)

	// 5. Edited message history.
	eMarker := randomMarker()
	draft := post(fmt.Sprintf("%s %s draft", mention, eMarker), chatID, 0)
	if _, err := driver.call(context.Background(), "editMessageText", map[string]any{
		"chat_id":    chatID,
		"message_id": mapInt64(draft, "message_id"),
		"text":       fmt.Sprintf("%s %s edited", mention, eMarker),
	}); err != nil {
		t.Fatalf("editMessageText: %v", err)
	}
	eAns := inbox.wait(t, func(msg map[string]any) bool {
		return inTopic(msg) && visibleTelegramText(msg) == eMarker+" edited"
	})
	recordTestedMsg(eAns)
	if mapInt64(nestedMap(eAns, "reply_to_message"), "message_id") != mapInt64(draft, "message_id") {
		t.Fatalf("edit reply did not reference draft %d", mapInt64(draft, "message_id"))
	}

	// 6. Long Markdown multi-part splitting.
	lMarker := randomMarker()
	post(fmt.Sprintf("%s %s long", mention, lMarker), chatID, 0)
	inbox.wait(t, func(msg map[string]any) bool {
		return inTopic(msg) && strings.Contains(visibleTelegramText(msg), "END "+lMarker+" 80")
	})
	secRe := regexp.MustCompile(regexp.QuoteMeta(lMarker) + `-(\d{4})`)
	var parts []string
	var sections []int
	for _, m := range inbox.messages {
		txt := visibleTelegramText(m)
		if inTopic(m) && strings.Contains(txt, lMarker) {
			recordTestedMsg(m)
			parts = append(parts, txt)
			for _, sub := range secRe.FindAllStringSubmatch(txt, -1) {
				n, _ := strconv.Atoi(sub[1])
				sections = append(sections, n)
			}
		}
	}
	if len(parts) < 2 {
		t.Fatalf("expected multiple Telegram messages for long reply, got %d", len(parts))
	}
	if len(sections) != 80 {
		t.Fatalf("expected 80 sections across chunks, got %d", len(sections))
	}
	for i, n := range sections {
		if n != i+1 {
			t.Fatalf("section %d out of order: got %d", i+1, n)
		}
	}

	// 7. Outbound attachment.
	aMarker := randomMarker()
	post(fmt.Sprintf("%s %s attach", mention, aMarker), chatID, 0)
	attached := inbox.wait(t, func(msg map[string]any) bool {
		doc := nestedMap(msg, "document")
		return inTopic(msg) && doc != nil && mapInt64(doc, "file_size") == int64(len(expectedAttachment))
	})
	recordTestedMsg(attached)
	gotAttBytes, err := driver.download(context.Background(), fmt.Sprint(nestedMap(attached, "document")["file_id"]))
	if err != nil {
		t.Fatalf("download outbound attachment: %v", err)
	}
	if !bytes.Equal(gotAttBytes, expectedAttachment) {
		t.Fatalf("outbound attachment content mismatch")
	}

	// 8. Inbound 4096-byte binary document download + echo.
	echoMarker := randomMarker()
	payload := make([]byte, 4096)
	_, _ = rand.Read(payload)
	sentDoc, err := driver.sendDocument(context.Background(), chatID, topicID, fmt.Sprintf("%s %s echo", mention, echoMarker), echoMarker+".bin", payload)
	if err != nil {
		t.Fatalf("driver sendDocument: %v", err)
	}
	driverSent[chatID] = append(driverSent[chatID], mapInt64(sentDoc, "message_id"))
	echoed := inbox.wait(t, func(msg map[string]any) bool {
		doc := nestedMap(msg, "document")
		return inTopic(msg) && doc != nil && mapInt64(doc, "file_size") == int64(len(payload))
	})
	recordTestedMsg(echoed)
	gotEchoBytes, err := driver.download(context.Background(), fmt.Sprint(nestedMap(echoed, "document")["file_id"]))
	if err != nil {
		t.Fatalf("download echoed attachment: %v", err)
	}
	if !bytes.Equal(gotEchoBytes, payload) {
		t.Fatalf("echoed binary attachment bytes mismatch")
	}

	// 9. dm:@handle outbound + inbound DM reply.
	dmMarker := randomMarker()
	post(fmt.Sprintf("%s %s dm", mention, dmMarker), chatID, 0)
	dmOut := inbox.wait(t, func(msg map[string]any) bool {
		return inDM(msg) && visibleTelegramText(msg) == dmMarker+" dm"
	})
	recordTestedMsg(dmOut)

	dmInMarker := randomMarker()
	dmAsked := post(dmInMarker+" reply", mention, 0)
	dmAns := inbox.wait(t, func(msg map[string]any) bool {
		return inDM(msg) && visibleTelegramText(msg) == dmInMarker+" reply"
	})
	recordTestedMsg(dmAns)
	if mapInt64(nestedMap(dmAns, "reply_to_message"), "message_id") != mapInt64(dmAsked, "message_id") {
		t.Fatalf("DM reply did not reference asked DM message %d", mapInt64(dmAsked, "message_id"))
	}

	// 10. Restart node using direct token option (no env var) and verify reply + zero token leak.
	activeNode.DumpEventsToFile(filepath.Join(artDir, "audit-env.jsonl"))
	if err := activeNode.Stop(); err != nil {
		t.Fatalf("stop node-env: %v", err)
	}
	if strings.Contains(activeNode.LogText(), testedToken) {
		t.Fatalf("bot token leaked into node-env.log")
	}
	activeNode = nil

	if err := bcnacceptance.WriteChannelNodeConfig(homeDir, agentID, "Telegram Test", "telegram", map[string]any{
		"token": testedToken,
	}); err != nil {
		t.Fatalf("write direct-token config: %v", err)
	}
	activeNode, err = bcnacceptance.StartBCNNode(bcnBin, homeDir, nil, filepath.Join(artDir, "node-direct.log"))
	if err != nil {
		t.Fatalf("start direct-token bcn: %v", err)
	}

	directMarker := randomMarker()
	directAsked := post(fmt.Sprintf("%s %s reply", mention, directMarker), chatID, 0)
	directAns := inbox.wait(t, func(msg map[string]any) bool {
		return inTopic(msg) && visibleTelegramText(msg) == directMarker+" reply"
	})
	recordTestedMsg(directAns)
	if mapInt64(nestedMap(directAns, "reply_to_message"), "message_id") != mapInt64(directAsked, "message_id") {
		t.Fatalf("direct-token reply did not reference asked message %d", mapInt64(directAsked, "message_id"))
	}
	if strings.Contains(activeNode.LogText(), testedToken) {
		t.Fatalf("bot token leaked into node-direct.log")
	}
}
