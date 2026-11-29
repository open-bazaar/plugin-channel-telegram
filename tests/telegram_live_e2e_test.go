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
	_ = mw.Close()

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

	bcnBin := resolveBCNBin(t)
	for _, opening := range []string{"topic", "group"} {
		t.Run("opening="+opening, func(t *testing.T) {
			runLiveTelegramScenario(t, bcnBin, testedToken, driverToken, chatID, topicID, opening)
		})
	}
}

func runLiveTelegramScenario(t *testing.T, bcnBin, testedToken, driverToken string, chatID, topicID int64, opening string) {
	artDir := artifactDir(t, "telegram-"+opening)
	tmp := t.TempDir()
	homeDir := filepath.Join(tmp, "home")
	const agentID = "telegram-test"

	tgZip := filepath.Join(tmp, "channel-telegram.zip")
	harnessZip := filepath.Join(tmp, "harness-e2e-echo.zip")
	packagePluginDir(t, "..", tgZip)
	packageFixtureHarness(t, harnessZip)

	installPluginZip(t, bcnBin, homeDir, tgZip)
	installPluginZip(t, bcnBin, homeDir, harnessZip)
	expectedAttachment := copyFixtureAttachment(t, homeDir, agentID)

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

	inbox := &tgInbox{bot: driver}
	if err := inbox.skipBacklog(context.Background()); err != nil {
		t.Fatalf("skip driver backlog: %v", err)
	}

	driverSent := make(map[int64][]int64)
	testedSent := make(map[int64][]int64)
	recordTestedMsg := func(msg map[string]any) {
		cid := mapInt64(nestedMap(msg, "chat"), "id")
		mid := mapInt64(msg, "message_id")
		if cid != 0 && mid != 0 {
			testedSent[cid] = append(testedSent[cid], mid)
		}
	}

	var activeNode *runningBCN
	collectOutboundTestedMsgs := func(node *runningBCN) {
		if node == nil {
			return
		}
		evs := node.RecordedEvents()
		for _, ev := range evs {
			if ev.Type != "channel.outbound.sent" {
				continue
			}
			target := fmt.Sprint(ev.Payload["target"])
			cid := chatID
			if strings.HasPrefix(target, "dm:") {
				rest := strings.TrimPrefix(target, "dm:")
				if idx := strings.Index(rest, ":"); idx >= 0 {
					rest = rest[:idx]
				}
				if parsed, perr := strconv.ParseInt(rest, 10, 64); perr == nil && parsed != 0 {
					cid = parsed
				}
			}
			rawIDs, _ := ev.Payload["providerMsgIds"].([]any)
			for _, rawID := range rawIDs {
				if mid, perr := strconv.ParseInt(fmt.Sprint(rawID), 10, 64); perr == nil && mid > 0 {
					testedSent[cid] = append(testedSent[cid], mid)
				}
			}
		}
	}
	t.Cleanup(func() {
		if activeNode != nil {
			collectOutboundTestedMsgs(activeNode)
			activeNode.DumpEventsToFile(filepath.Join(artDir, "audit.jsonl"))
			_ = activeNode.Stop()
		}
		for cid, ids := range driverSent {
			if len(ids) > 0 {
				_, _ = driver.call(context.Background(), "deleteMessages", map[string]any{"chat_id": cid, "message_ids": ids})
			}
		}
		for cid, ids := range testedSent {
			if len(ids) > 0 {
				_, _ = tested.call(context.Background(), "deleteMessages", map[string]any{"chat_id": cid, "message_ids": ids})
			}
		}
	})

	post := func(text string, to any, replyID int64) map[string]any {
		params := map[string]any{"chat_id": to, "text": text}
		if cid, ok := to.(int64); ok && cid == chatID {
			params["message_thread_id"] = topicID
		}
		if replyID > 0 {
			params["reply_parameters"] = map[string]any{"message_id": replyID}
		}
		raw, err := driver.call(context.Background(), "sendMessage", params)
		if err != nil {
			t.Fatalf("driver sendMessage failed: %v", err)
		}
		var msg map[string]any
		_ = json.Unmarshal(raw, &msg)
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
		return mapInt64(nestedMap(msg, "from"), "id") == testedMe.ID &&
			nestedMap(msg, "chat")["type"] == "private"
	}

	// Start node with inline token first.
	writeTelegramConfig(t, homeDir, agentID, testedToken, "")
	activeNode = startBCNNode(t, bcnBin, homeDir, nil, filepath.Join(artDir, "node-inline.log"))

	// 1. Connected identity + connection context + real 409 conflict recovery (0.3 F146 parity).
	const expectedConn = "channel-telegram-1"
	connAudit, err := activeNode.WaitEvent(60*time.Second, 0, func(ev auditEvent) bool {
		return ev.Type == "channel.connection.connected" && ev.PluginID == "channel-telegram"
	})
	if err != nil {
		t.Fatalf("wait channel.connection.connected: %v\nlog:\n%s", err, activeNode.LogText())
	}
	if fmt.Sprint(connAudit.Context["connection"]) != expectedConn {
		t.Fatalf("expected channel.connection.connected context.connection=%q, got %+v", expectedConn, connAudit.Context)
	}
	connected, err := activeNode.WaitEvent(60*time.Second, 0, func(ev auditEvent) bool {
		return ev.Type == "channel.connected" && ev.PluginID == "channel-telegram"
	})
	if err != nil {
		t.Fatalf("wait channel.connected: %v\nlog:\n%s", err, activeNode.LogText())
	}
	idMap, _ := connected.Payload["identity"].(map[string]any)
	if fmt.Sprint(idMap["id"]) != strconv.FormatInt(testedMe.ID, 10) {
		t.Fatalf("unexpected connected identity: %+v", idMap)
	}

	conflictAfterSeq := connected.Seq
	conflictDeadline := time.Now().Add(liveWaitTimeout)
	var failedEv auditEvent
	for time.Now().Before(conflictDeadline) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		_, _ = tested.call(ctx, "getUpdates", map[string]any{"timeout": 5})
		cancel()
		evs, err := activeNode.EventsSinceAll(conflictAfterSeq)
		if err == nil {
			for _, ev := range evs {
				if ev.Seq > conflictAfterSeq {
					conflictAfterSeq = ev.Seq
				}
				if ev.Type == "channel.connection.failed" && ev.PluginID == "channel-telegram" {
					failedEv = ev
					break
				}
			}
		}
		if failedEv.Seq > 0 {
			break
		}
		time.Sleep(500 * time.Millisecond)
	}
	if failedEv.Seq == 0 {
		t.Fatalf("did not observe channel.connection.failed on 409 conflict")
	}
	if fmt.Sprint(failedEv.Context["connection"]) != expectedConn {
		t.Fatalf("expected 409 channel.connection.failed context.connection=%q, got %+v", expectedConn, failedEv.Context)
	}
	if r, ok := failedEv.Payload["retry_in_ms"].(float64); !ok || r <= 0 {
		t.Fatalf("expected 409 channel.connection.failed retry_in_ms > 0, got %+v", failedEv.Payload)
	}
	if errKind := strings.TrimSpace(fmt.Sprint(failedEv.Error["kind"])); errKind == "" || errKind == "<nil>" {
		t.Fatalf("expected 409 channel.connection.failed error.kind non-empty, got %+v", failedEv.Error)
	}
	recovered, err := activeNode.WaitEvent(liveWaitTimeout, failedEv.Seq, func(ev auditEvent) bool {
		return ev.Type == "channel.connection.connected" && ev.PluginID == "channel-telegram"
	})
	if err != nil {
		t.Fatalf("wait channel.connection.connected after 409 conflict: %v", err)
	}
	if fmt.Sprint(recovered.Context["connection"]) != expectedConn {
		t.Fatalf("expected recovered context.connection=%q, got %+v", expectedConn, recovered.Context)
	}

	// 2. Opening message + pending review + approve + reply verification.
	marker := randomMarker(t)
	var asked map[string]any
	if opening == "group" {
		raw, err := driver.call(context.Background(), "sendMessage", map[string]any{
			"chat_id": chatID,
			"text":    fmt.Sprintf("%s %s reply", mention, marker),
		})
		if err != nil {
			t.Fatalf("send group opening: %v", err)
		}
		_ = json.Unmarshal(raw, &asked)
		driverSent[chatID] = append(driverSent[chatID], mapInt64(asked, "message_id"))
	} else {
		asked = post(fmt.Sprintf("%s %s reply", mention, marker), chatID, 0)
	}

	t.Logf("posted opening (%s) msg_id=%d chat=%d topic=%d", opening, mapInt64(asked, "message_id"), chatID, topicID)

	expectedTarget := fmt.Sprintf("group:%d", chatID)
	if opening == "topic" {
		expectedTarget = fmt.Sprintf("group:%d:topic:%d", chatID, topicID)
	}
	var reviewConv reviewConversation
	var lastRevs []reviewConversation
	revDeadline := time.Now().Add(liveWaitTimeout)
	for time.Now().Before(revDeadline) {
		revs, _ := activeNode.ListPendingReviews(agentID)
		lastRevs = revs
		for _, r := range revs {
			if r.ProviderTarget == expectedTarget || r.Target == expectedTarget {
				reviewConv = r
				break
			}
		}
		if reviewConv.ID != "" {
			break
		}
		time.Sleep(500 * time.Millisecond)
	}
	if reviewConv.ID == "" {
		evs, _ := activeNode.EventsSinceAll(0)
		t.Fatalf("timed out waiting for pending review on target %s (pending=%+v, events=%d)", expectedTarget, lastRevs, len(evs))
	}
	if opening == "topic" {
		// 0.3 parity (test_e2e.py:364-370, F146): opening in a forum topic must ALSO emit the
		// main-group placeholder channel.received before approving the topic.
		groupTarget := fmt.Sprintf("group:%d", chatID)
		sawGroupReceived := false
		for _, ev := range activeNode.RecordedEvents() {
			if ev.Type == "channel.received" && fmt.Sprint(ev.Payload["target"]) == groupTarget {
				sawGroupReceived = true
				break
			}
		}
		if !sawGroupReceived {
			t.Fatalf("opening=topic expected channel.received for parent group target %s", groupTarget)
		}
	}
	runBCN(t, bcnBin, homeDir, nil, "agent", "review", "approve", reviewConv.ID)

	answer := inbox.wait(t, func(msg map[string]any) bool {
		return mapInt64(nestedMap(msg, "from"), "id") == testedMe.ID &&
			mapInt64(nestedMap(msg, "chat"), "id") == chatID &&
			visibleTelegramText(msg) == marker+" reply"
	})
	recordTestedMsg(answer)
	if mapInt64(nestedMap(answer, "reply_to_message"), "message_id") != mapInt64(asked, "message_id") {
		t.Fatalf("reply did not reference asked message %d: %+v", mapInt64(asked, "message_id"), answer)
	}

	// 3. Quoted message backfill (also verifies parent group -> topic cascade when opening == "group").
	qMarker := randomMarker(t)
	var original map[string]any
	if opening == "group" {
		raw, err := tested.call(context.Background(), "sendMessage", map[string]any{
			"chat_id":           chatID,
			"message_thread_id": topicID,
			"text":              qMarker + " original",
		})
		if err != nil {
			t.Fatalf("tested sendMessage original: %v", err)
		}
		_ = json.Unmarshal(raw, &original)
		recordTestedMsg(original)
	} else {
		original = post(qMarker+" original", chatID, 0)
	}
	post(fmt.Sprintf("%s %s quote", mention, qMarker), chatID, mapInt64(original, "message_id"))
	qAns := inbox.wait(t, func(msg map[string]any) bool {
		return inTopic(msg) && visibleTelegramText(msg) == qMarker+" original"
	})
	recordTestedMsg(qAns)

	// 4. Edited message.
	eMarker := randomMarker(t)
	draft := post(fmt.Sprintf("%s %s draft", mention, eMarker), chatID, 0)
	time.Sleep(1 * time.Second)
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

	// 5. Long Markdown multi-part chunking.
	lMarker := randomMarker(t)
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

	// 6. Outbound attachment.
	aMarker := randomMarker(t)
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

	// 7. Inbound 4096-byte binary document download + echo.
	echoMarker := randomMarker(t)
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

	// 8. dm:@handle outbound + inbound DM reply.
	dmMarker := randomMarker(t)
	post(fmt.Sprintf("%s %s dm", mention, dmMarker), chatID, 0)
	dmOut := inbox.wait(t, func(msg map[string]any) bool {
		return inDM(msg) && visibleTelegramText(msg) == dmMarker+" dm"
	})
	recordTestedMsg(dmOut)

	dmInMarker := randomMarker(t)
	dmAsked := post(dmInMarker+" reply", mention, 0)
	dmAns := inbox.wait(t, func(msg map[string]any) bool {
		return inDM(msg) && visibleTelegramText(msg) == dmInMarker+" reply"
	})
	recordTestedMsg(dmAns)
	if mapInt64(nestedMap(dmAns, "reply_to_message"), "message_id") != mapInt64(dmAsked, "message_id") {
		t.Fatalf("DM reply did not reference asked DM message %d", mapInt64(dmAsked, "message_id"))
	}

	// 9. Restart node using tokenEnv (no inline token) and verify live reply + zero token leak.
	collectOutboundTestedMsgs(activeNode)
	activeNode.DumpEventsToFile(filepath.Join(artDir, "audit-inline.jsonl"))
	_ = activeNode.Stop()
	if strings.Contains(activeNode.LogText(), testedToken) {
		t.Fatalf("bot token leaked into node-inline.log")
	}
	activeNode = nil

	writeTelegramConfig(t, homeDir, agentID, "", "TELEGRAM_TEST_BOT_TOKEN")
	activeNode = startBCNNode(t, bcnBin, homeDir, map[string]string{
		"TELEGRAM_TEST_BOT_TOKEN": testedToken,
	}, filepath.Join(artDir, "node-env.log"))

	envMarker := randomMarker(t)
	envAsked := post(fmt.Sprintf("%s %s reply", mention, envMarker), chatID, 0)
	envAns := inbox.wait(t, func(msg map[string]any) bool {
		return inTopic(msg) && visibleTelegramText(msg) == envMarker+" reply"
	})
	recordTestedMsg(envAns)
	if mapInt64(nestedMap(envAns, "reply_to_message"), "message_id") != mapInt64(envAsked, "message_id") {
		t.Fatalf("tokenEnv reply did not reference asked message %d", mapInt64(envAsked, "message_id"))
	}
	if strings.Contains(activeNode.LogText(), testedToken) {
		t.Fatalf("bot token leaked into node-env.log")
	}
}
