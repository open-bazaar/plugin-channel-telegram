package telegram_test

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"
)

func TestOfflinePackageAndInspect(t *testing.T) {
	bcnBin := resolveBCNBin(t)
	tmp := t.TempDir()
	zipPath := filepath.Join(tmp, "plugin.zip")
	entries := packagePluginDir(t, "..", zipPath)

	for _, name := range []string{"plugin.toml", "index.lua", "api.lua", "markdown.lua", "outbound.lua", "LICENSE"} {
		if !slices.Contains(entries, name) {
			t.Fatalf("packaged plugin.zip missing %q; entries=%v", name, entries)
		}
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry, "tests/") || strings.HasPrefix(entry, ".github/") {
			t.Fatalf("packaged plugin.zip leaked excluded file %q", entry)
		}
	}

	homeDir := filepath.Join(tmp, "home")
	installPluginZip(t, bcnBin, homeDir, zipPath)
	out := runBCN(t, bcnBin, homeDir, nil, "plugin", "list")
	if !strings.Contains(out, "channel-telegram") || !strings.Contains(out, "enabled") {
		t.Fatalf("unexpected bcn plugin list output:\n%s", out)
	}
}

type mockTelegramSent struct {
	Method          string
	ChatID          string
	MessageThreadID int64
	ReplyToMsgID    int64
	Markdown        string
	Text            string
	Filename        string
	DocumentBytes   []byte
	MessageID       int64
	ReplyMarkup     map[string]any
}

type mockTelegramServer struct {
	token string
	srv   *httptest.Server

	mu                sync.Mutex
	nextUpdateID      int64
	nextMessageID     int64
	updates           []map[string]any
	updateNotify      chan struct{}
	sent              []mockTelegramSent
	edited            []mockTelegramSent
	chatActions       []string
	getFileCalls      []string
	answeredCallbacks []map[string]any
	files             map[string][]byte
	inject409Once     bool
}

func newMockTelegramServer(token string) *mockTelegramServer {
	m := &mockTelegramServer{
		token:         token,
		nextUpdateID:  100,
		nextMessageID: 500,
		updateNotify:  make(chan struct{}, 16),
		files:         make(map[string][]byte),
	}
	m.srv = httptest.NewServer(http.HandlerFunc(m.handle))
	return m
}

func (m *mockTelegramServer) Close() { m.srv.Close() }

func (m *mockTelegramServer) pushUpdate(upd map[string]any) {
	m.mu.Lock()
	m.nextUpdateID++
	upd["update_id"] = m.nextUpdateID
	m.updates = append(m.updates, upd)
	m.mu.Unlock()
	select {
	case m.updateNotify <- struct{}{}:
	default:
	}
}

func (m *mockTelegramServer) addFile(fileID string, data []byte) {
	m.mu.Lock()
	m.files[fileID] = append([]byte(nil), data...)
	m.mu.Unlock()
}

func (m *mockTelegramServer) trigger409Once() {
	m.mu.Lock()
	m.inject409Once = true
	m.mu.Unlock()
	select {
	case m.updateNotify <- struct{}{}:
	default:
	}
}

func (m *mockTelegramServer) waitSent(t *testing.T, timeout time.Duration, pred func(mockTelegramSent) bool) mockTelegramSent {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		m.mu.Lock()
		for _, item := range m.sent {
			if pred(item) {
				m.mu.Unlock()
				return item
			}
		}
		m.mu.Unlock()
		time.Sleep(50 * time.Millisecond)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	t.Fatalf("timed out waiting for mock telegram outbound; observed %d sends: %+v", len(m.sent), m.sent)
	return mockTelegramSent{}
}

func (m *mockTelegramServer) allSent() []mockTelegramSent {
	m.mu.Lock()
	defer m.mu.Unlock()
	return append([]mockTelegramSent(nil), m.sent...)
}

func (m *mockTelegramServer) handle(w http.ResponseWriter, r *http.Request) {
	filePrefix := "/file/bot" + m.token + "/files/"
	if strings.HasPrefix(r.URL.Path, filePrefix) {
		id := strings.TrimPrefix(r.URL.Path, filePrefix)
		m.mu.Lock()
		data, ok := m.files[id]
		m.mu.Unlock()
		if !ok {
			http.NotFound(w, r)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(data)
		return
	}

	prefix := "/bot" + m.token + "/"
	if !strings.HasPrefix(r.URL.Path, prefix) {
		w.WriteHeader(http.StatusUnauthorized)
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error_code": 401, "description": "Unauthorized"})
		return
	}
	method := strings.TrimPrefix(r.URL.Path, prefix)

	switch method {
	case "getMe":
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok": true,
			"result": map[string]any{
				"id":         900001,
				"is_bot":     true,
				"first_name": "MockE2E",
				"username":   "mock_e2e_bot",
			},
		})
	case "sendChatAction":
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		m.mu.Lock()
		m.chatActions = append(m.chatActions, fmt.Sprint(payload["action"]))
		m.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": true})
	case "answerCallbackQuery":
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		m.mu.Lock()
		m.answeredCallbacks = append(m.answeredCallbacks, payload)
		m.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": true})
	case "editMessageText":
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		rec := mockTelegramSent{
			Method: method,
			ChatID: fmt.Sprint(payload["chat_id"]),
		}
		if mid, ok := payload["message_id"].(float64); ok {
			rec.MessageID = int64(mid)
		}
		if rm, ok := payload["rich_message"].(map[string]any); ok {
			if md, ok := rm["markdown"].(string); ok {
				rec.Markdown = md
			}
		}
		if mk, ok := payload["reply_markup"].(map[string]any); ok {
			rec.ReplyMarkup = mk
		}
		m.mu.Lock()
		m.edited = append(m.edited, rec)
		m.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": true})
	case "getUpdates":
		var req struct {
			Offset  int64 `json:"offset"`
			Timeout int   `json:"timeout"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		deadline := time.Now().Add(400 * time.Millisecond)
		for {
			m.mu.Lock()
			if m.inject409Once {
				m.inject409Once = false
				m.mu.Unlock()
				w.WriteHeader(http.StatusConflict)
				_ = json.NewEncoder(w).Encode(map[string]any{
					"ok":          false,
					"error_code":  409,
					"description": "Conflict: terminated by other getUpdates request",
				})
				return
			}
			var batch []map[string]any
			for _, u := range m.updates {
				uid, _ := u["update_id"].(int64)
				if uid >= req.Offset {
					batch = append(batch, u)
				}
			}
			m.mu.Unlock()
			if len(batch) > 0 || time.Now().After(deadline) {
				if batch == nil {
					batch = []map[string]any{}
				}
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": batch})
				return
			}
			select {
			case <-m.updateNotify:
			case <-r.Context().Done():
				return
			case <-time.After(30 * time.Millisecond):
			}
		}
	case "sendRichMessage", "sendMessage":
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		m.mu.Lock()
		m.nextMessageID++
		msgID := m.nextMessageID
		rec := mockTelegramSent{
			Method:    method,
			ChatID:    fmt.Sprint(payload["chat_id"]),
			MessageID: msgID,
		}
		if tid, ok := payload["message_thread_id"].(float64); ok {
			rec.MessageThreadID = int64(tid)
		}
		if rp, ok := payload["reply_parameters"].(map[string]any); ok {
			if mid, ok := rp["message_id"].(float64); ok {
				rec.ReplyToMsgID = int64(mid)
			}
		}
		if rm, ok := payload["rich_message"].(map[string]any); ok {
			if md, ok := rm["markdown"].(string); ok {
				rec.Markdown = md
			}
		}
		if txt, ok := payload["text"].(string); ok {
			rec.Text = txt
		}
		if mk, ok := payload["reply_markup"].(map[string]any); ok {
			rec.ReplyMarkup = mk
		}
		m.sent = append(m.sent, rec)
		m.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok": true,
			"result": map[string]any{
				"message_id": msgID,
				"date":       time.Now().Unix(),
				"chat":       map[string]any{"id": payload["chat_id"], "type": "supergroup"},
			},
		})
	case "sendDocument", "sendPhoto":
		_ = r.ParseMultipartForm(16 << 20)
		field := "document"
		if method == "sendPhoto" {
			field = "photo"
		}
		f, fh, err := r.FormFile(field)
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error_code": 400, "description": err.Error()})
			return
		}
		data, _ := io.ReadAll(f)
		_ = f.Close()
		m.mu.Lock()
		m.nextMessageID++
		msgID := m.nextMessageID
		tid, _ := strconv.ParseInt(r.FormValue("message_thread_id"), 10, 64)
		m.sent = append(m.sent, mockTelegramSent{
			Method:          method,
			ChatID:          r.FormValue("chat_id"),
			MessageThreadID: tid,
			Filename:        fh.Filename,
			DocumentBytes:   data,
			MessageID:       msgID,
		})
		m.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok": true,
			"result": map[string]any{
				"message_id": msgID,
				"date":       time.Now().Unix(),
				"document":   map[string]any{"file_id": fmt.Sprintf("sent-%d", msgID), "file_name": fh.Filename, "file_size": len(data)},
			},
		})
	case "getFile":
		var req struct {
			FileID string `json:"file_id"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		m.mu.Lock()
		m.getFileCalls = append(m.getFileCalls, req.FileID)
		m.mu.Unlock()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok": true,
			"result": map[string]any{
				"file_id":   req.FileID,
				"file_path": "files/" + req.FileID,
			},
		})
	default:
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "result": true})
	}
}

func randomMarker(t *testing.T) string {
	t.Helper()
	var b [6]byte
	if _, err := rand.Read(b[:]); err != nil {
		t.Fatal(err)
	}
	return "e2e-" + hex.EncodeToString(b[:])
}

func TestOfflineMockTelegramE2E(t *testing.T) {
	bcnBin := resolveBCNBin(t)
	tmp := t.TempDir()
	homeDir := filepath.Join(tmp, "home")
	const mockToken = "900001:MOCK_TEST_TOKEN_DO_NOT_LEAK"
	const agentID = "telegram-mock-test"
	const chatID int64 = -1001234567890
	const topicID int64 = 42

	tgZip := filepath.Join(tmp, "channel-telegram.zip")
	harnessZip := filepath.Join(tmp, "harness-e2e-echo.zip")
	packagePluginDir(t, "..", tgZip)
	packageFixtureHarness(t, harnessZip)

	installPluginZip(t, bcnBin, homeDir, tgZip)
	installPluginZip(t, bcnBin, homeDir, harnessZip)
	patchReceiptOverrides(t, homeDir, "channel-telegram", receiptOverrides{
		Network:      []string{"127.0.0.1"},
		PrivateHosts: []string{"127.0.0.1"},
	})
	patchReceiptOverrides(t, homeDir, "harness-e2e-echo", receiptOverrides{
		ExecOverrides: map[string]string{"bcn": bcnBin},
	})
	expectedAttachment := copyFixtureAttachment(t, homeDir, agentID)

	mock := newMockTelegramServer(mockToken)
	defer mock.Close()

	writeTelegramConfig(t, homeDir, agentID, mock.srv.URL, mockToken, "", 1)
	node := startBCNNode(t, bcnBin, homeDir, nil, filepath.Join(tmp, "node-1.log"))
	defer func() {
		if t.Failed() {
			evs, _ := node.EventsSince(0)
			t.Logf("audit events (%d): %+v\nnode log:\n%s", len(evs), evs, node.LogText())
		}
		_ = node.Stop()
	}()

	// 1. Verify connected event with mock bot identity.
	connected, err := node.WaitEvent(20*time.Second, 0, func(ev auditEvent) bool {
		return ev.Type == "channel.connected" && ev.PluginID == "channel-telegram"
	})
	if err != nil {
		t.Fatalf("waiting for channel.connected: %v\nlog:\n%s", err, node.LogText())
	}
	idMap, _ := connected.Payload["identity"].(map[string]any)
	if fmt.Sprint(idMap["id"]) != "900001" {
		t.Fatalf("unexpected bot identity: %+v", idMap)
	}

	mentionEntities := []map[string]any{{"type": "mention", "offset": 0, "length": len("@mock_e2e_bot")}}

	// 2. Verify 409 conflict reconnect does not kill polling.
	mock.trigger409Once()
	nowSec := time.Now().Unix()
	marker := randomMarker(t)
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        1001,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              nowSec,
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot " + marker + " reply",
			"entities":          mentionEntities,
		},
	})

	// 3. Pending review must appear; approve via bcn CLI -> reply delivered!
	var pending []reviewConversation
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		pending, _ = node.ListPendingReviews(agentID)
		if len(pending) > 0 {
			break
		}
		time.Sleep(150 * time.Millisecond)
	}
	if len(pending) == 0 {
		t.Fatalf("expected pending review for topic conversation\nlog:\n%s", node.LogText())
	}
	runBCN(t, bcnBin, homeDir, nil, "agent", "review", "approve", pending[0].ID)

	gotReply := mock.waitSent(t, 20*time.Second, func(s mockTelegramSent) bool {
		return strings.TrimSpace(s.Markdown) == marker+" reply"
	})
	if gotReply.ReplyToMsgID != 1001 || gotReply.MessageThreadID != topicID {
		t.Fatalf("unexpected reply metadata: %+v", gotReply)
	}

	// 4. Quoted message backfill.
	qMarker := randomMarker(t)
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        1003,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot " + qMarker + " quote",
			"entities":          mentionEntities,
			"reply_to_message": map[string]any{
				"message_id": 1002,
				"date":       time.Now().Unix() - 1,
				"chat":       map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
				"from":       map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
				"text":       qMarker + " original",
			},
		},
	})
	mock.waitSent(t, 20*time.Second, func(s mockTelegramSent) bool {
		return strings.TrimSpace(s.Markdown) == qMarker+" original"
	})

	// 5. Edited message history check.
	eMarker := randomMarker(t)
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        1004,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot " + eMarker + " draft",
			"entities":          mentionEntities,
		},
	})
	time.Sleep(300 * time.Millisecond)
	mock.pushUpdate(map[string]any{
		"edited_message": map[string]any{
			"message_id":        1004,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"edit_date":         time.Now().Unix() + 1,
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot " + eMarker + " edited",
			"entities":          mentionEntities,
		},
	})
	gotEdit := mock.waitSent(t, 20*time.Second, func(s mockTelegramSent) bool {
		return strings.TrimSpace(s.Markdown) == eMarker+" edited"
	})
	if gotEdit.ReplyToMsgID != 1004 {
		t.Fatalf("expected edit reply to 1004, got %+v", gotEdit)
	}

	// 6. Long Markdown chunking (>32 KiB splits into multiple sendRichMessage parts).
	lMarker := randomMarker(t)
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        1005,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot " + lMarker + " long",
			"entities":          mentionEntities,
		},
	})
	mock.waitSent(t, 20*time.Second, func(s mockTelegramSent) bool {
		return strings.Contains(s.Markdown, "END "+lMarker+" 80")
	})
	secRe := regexp.MustCompile(regexp.QuoteMeta(lMarker) + `-(\d{4})`)
	var parts []string
	var sections []int
	for _, s := range mock.allSent() {
		if strings.Contains(s.Markdown, lMarker) {
			parts = append(parts, s.Markdown)
			for _, sub := range secRe.FindAllStringSubmatch(s.Markdown, -1) {
				n, _ := strconv.Atoi(sub[1])
				sections = append(sections, n)
			}
		}
	}
	if len(parts) < 2 {
		t.Fatalf("expected multi-part split for long message, got %d part(s)", len(parts))
	}
	if len(sections) != 80 {
		t.Fatalf("expected 80 sections across chunks, got %d", len(sections))
	}

	// 7. Outbound attachment round-trip.
	aMarker := randomMarker(t)
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        1006,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot " + aMarker + " attach",
			"entities":          mentionEntities,
		},
	})
	gotAtt := mock.waitSent(t, 20*time.Second, func(s mockTelegramSent) bool {
		return s.Method == "sendDocument" && len(s.DocumentBytes) == len(expectedAttachment)
	})
	if string(gotAtt.DocumentBytes) != string(expectedAttachment) {
		t.Fatalf("outbound attachment content mismatch")
	}

	// 8. Inbound binary document download + echo.
	echoMarker := randomMarker(t)
	payload := make([]byte, 4096)
	_, _ = rand.Read(payload)
	mock.addFile("in-bin-1", payload)
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        1007,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"caption":           "@mock_e2e_bot " + echoMarker + " echo",
			"caption_entities":  mentionEntities,
			"document":          map[string]any{"file_id": "in-bin-1", "file_name": echoMarker + ".bin", "file_size": len(payload)},
		},
	})
	gotEcho := mock.waitSent(t, 20*time.Second, func(s mockTelegramSent) bool {
		return s.Method == "sendDocument" && len(s.DocumentBytes) == len(payload)
	})
	if string(gotEcho.DocumentBytes) != string(payload) {
		t.Fatalf("echoed binary attachment bytes mismatch")
	}

	// 9. dm:@handle resolution from cached group participant.
	dmMarker := randomMarker(t)
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        1008,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot " + dmMarker + " dm",
			"entities":          mentionEntities,
		},
	})
	gotDM := mock.waitSent(t, 20*time.Second, func(s mockTelegramSent) bool {
		return s.ChatID == "777001" && strings.TrimSpace(s.Markdown) == dmMarker+" dm"
	})
	if gotDM.MessageThreadID != 0 {
		t.Fatalf("DM unexpectedly carried message_thread_id=%d", gotDM.MessageThreadID)
	}

	// 10. Restart using tokenEnv (no inline token) and verify secret redaction in logs.
	if err := node.Stop(); err != nil {
		t.Logf("node-1 stop returned: %v", err)
	}
	if strings.Contains(node.LogText(), mockToken) {
		t.Fatalf("bot token leaked into node-1.log")
	}

	writeTelegramConfig(t, homeDir, agentID, mock.srv.URL, "", "TELEGRAM_MOCK_ENV_TOKEN", 1)
	node2 := startBCNNode(t, bcnBin, homeDir, map[string]string{
		"TELEGRAM_MOCK_ENV_TOKEN": mockToken,
	}, filepath.Join(tmp, "node-2.log"))
	defer func() { _ = node2.Stop() }()

	envMarker := randomMarker(t)
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        1009,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Mock Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot " + envMarker + " reply",
			"entities":          mentionEntities,
		},
	})
	mock.waitSent(t, 20*time.Second, func(s mockTelegramSent) bool {
		return strings.TrimSpace(s.Markdown) == envMarker+" reply" && s.ReplyToMsgID == 1009
	})
	_ = node2.Stop()
	if strings.Contains(node2.LogText(), mockToken) {
		t.Fatalf("bot token leaked into node-2.log")
	}
}

func TestOfflineTelegramParityLosslessImageFenceNoRedownloadAnd401FastFail(t *testing.T) {
	bcnBin := resolveBCNBin(t)
	tmp := t.TempDir()
	homeDir := filepath.Join(tmp, "home")
	const mockToken = "900001:PARITY_TEST_TOKEN"
	const agentID = "telegram-parity-test"
	const chatID int64 = -100999888777
	const topicID int64 = 7

	// Build a minimal deterministic harness supporting approval + image send via bcc.
	harnDir := filepath.Join(tmp, "harness-parity")
	if err := os.MkdirAll(harnDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(harnDir, "plugin.toml"), []byte(`id = "harness-tg-parity"
name = "TG Parity Harness"
kind = "harness"
version = "0.4.0-rc.1"
api_version = 1
min_host_version = "0.4.0-rc.1"
license = "Apache-2.0"
main = "index.lua"
capabilities = ["approval"]

[permissions]
exec = ["bcc"]
env = true
`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(harnDir, "index.lua"), []byte(`local task = require("bazaar.task")
local process = require("bazaar.process")
local sessions = {}

local function openSession(_ctx, _cfg, inp, emit)
  local sid = tostring(inp.sessionId or "s1")
  sessions[sid] = { workspace = inp.workspace, env = inp.env, emit = emit, pending = {} }
  emit({ type = "session_started", sessionId = sid, providerSessionId = sid, model = "tg-parity" })
  return { sessionId = sid, providerSessionId = sid, model = "tg-parity" }
end

local function startTurn(sessionId, input)
  local s = sessions[sessionId]
  local turnId = tostring((type(input) == "table" and input.turnId) or "turn-1")
  s.emit({ type = "turn_started", sessionId = sessionId, turnId = turnId })
  local check = process.exec({ command = "bcc", args = { "message", "check" }, cwd = s.workspace, env = s.env, timeoutMs = 15000 })
  local out = tostring(check.stdout or "")
  if out:find("edit_of=", 1, true) then
    s.sawEdit = true
  end
  local target = out:match("%[target=(.-) msg=")
  if out:find("ASK_APPROVAL", 1, true) then
    local ch = task.channel(1)
    s.pending["req-fence-1"] = ch
    s.emit({
      type = "approval_requested",
      sessionId = sessionId,
      turnId = turnId,
      requestId = "req-fence-1",
      title = s.sawEdit and "Run command [edit_seen]" or "Run command",
      description = "rm -rf *.log *.tmp && echo ` + "`" + "`" + "`" + `triple` + "`" + "`" + "`" + ` && " .. string.rep("中", 12000),
      allowedScopes = { "once" },
    })
    ch:recv(15000)
  elseif out:find("SEND_PNG", 1, true) and target then
    local res = process.exec({ command = "bcc", args = { "message", "send", "--target", target, "--attachment", "pixel.png" }, stdin = "png attached", cwd = s.workspace, env = s.env, timeoutMs = 15000 })
    if res.code ~= 0 then
      error("bcc send failed: " .. tostring(res.stderr or res.stdout))
    end
  end
  s.emit({ type = "turn_completed", sessionId = sessionId, turnId = turnId })
  return { status = "completed" }
end

local function respondApproval(sessionId, requestId, decision, reason)
  local s = sessions[sessionId]
  if s and s.pending[requestId] then
    s.pending[requestId]:try_send({ decision = decision, reason = reason })
    s.pending[requestId] = nil
  end
end

local function cancelTurn() return true end
local function closeSession(sessionId) sessions[sessionId] = nil end

return { openSession = openSession, startTurn = startTurn, cancelTurn = cancelTurn, respondApproval = respondApproval, closeSession = closeSession }
`), 0o600); err != nil {
		t.Fatal(err)
	}

	tgZip := filepath.Join(tmp, "channel-telegram.zip")
	harnZip := filepath.Join(tmp, "harness-tg-parity.zip")
	packagePluginDir(t, "..", tgZip)
	packagePluginDir(t, harnDir, harnZip)
	installPluginZip(t, bcnBin, homeDir, tgZip)
	installPluginZip(t, bcnBin, homeDir, harnZip)
	patchReceiptOverrides(t, homeDir, "channel-telegram", receiptOverrides{
		Network:      []string{"127.0.0.1"},
		PrivateHosts: []string{"127.0.0.1"},
	})

	// Place a real PNG fixture in the agent workspace.
	wsDir := filepath.Join(homeDir, "workspaces", agentID)
	if err := os.MkdirAll(wsDir, 0o755); err != nil {
		t.Fatal(err)
	}
	pngBytes := []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R'}
	if err := os.WriteFile(filepath.Join(wsDir, "pixel.png"), pngBytes, 0o600); err != nil {
		t.Fatal(err)
	}

	mock := newMockTelegramServer(mockToken)
	defer mock.Close()

	cfgToml := fmt.Sprintf(`version = 1
revision = 1

[[agents]]
id = %q
name = "TG Parity"
mode = "session"
sandbox = "workspace-write"

  [[agents.channels]]
  id = "tg-1"
  plugin = "channel-telegram"

    [agents.channels.options]
    apiBase = %q
    token = %q
    pollTimeoutSec = 1

  [[agents.harnesses]]
  id = "h-1"
  plugin = "harness-tg-parity"
`, agentID, mock.srv.URL, mockToken)
	if err := os.WriteFile(filepath.Join(homeDir, "config.toml"), []byte(cfgToml), 0o600); err != nil {
		t.Fatal(err)
	}

	node := startBCNNode(t, bcnBin, homeDir, nil, filepath.Join(tmp, "node-parity.log"))
	defer func() {
		if t.Failed() {
			evs, _ := node.EventsSince(0)
			t.Logf("audit events (%d): %+v\nlog:\n%s", len(evs), evs, node.LogText())
		}
		_ = node.Stop()
	}()

	if _, err := node.WaitEvent(15*time.Second, 0, func(ev auditEvent) bool {
		return ev.Type == "channel.connected"
	}); err != nil {
		t.Fatalf("wait connected: %v", err)
	}

	mention := []map[string]any{{"type": "mention", "offset": 0, "length": len("@mock_e2e_bot")}}

	// 1. Send PNG attachment + quote a parent with media -> must use sendDocument (NEVER sendPhoto),
	//    must fire event-driven sendChatAction("typing"), and must NEVER call getFile for quoted parent media!
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        2001,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Parity Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot SEND_PNG",
			"entities":          mention,
			"reply_to_message": map[string]any{
				"message_id": 2000,
				"date":       time.Now().Unix() - 1,
				"chat":       map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Parity Group"},
				"from":       map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
				"caption":    "quoted parent with media",
				"document":   map[string]any{"file_id": "quoted-doc-do-not-download", "file_name": "old.bin"},
			},
		},
	})

	var pending []reviewConversation
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		pending, _ = node.ListPendingReviews(agentID)
		if len(pending) > 0 {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if len(pending) == 0 {
		t.Fatal("expected pending review")
	}
	runBCN(t, bcnBin, homeDir, nil, "agent", "review", "approve", pending[0].ID)

	gotDoc := mock.waitSent(t, 15*time.Second, func(s mockTelegramSent) bool {
		return s.Method == "sendDocument" && s.Filename == "pixel.png"
	})
	if string(gotDoc.DocumentBytes) != string(pngBytes) {
		t.Fatalf("lossless PNG bytes mismatch")
	}
	for _, s := range mock.allSent() {
		if s.Method == "sendPhoto" {
			t.Fatalf("I14 regression: image was sent via lossy sendPhoto instead of sendDocument")
		}
	}

	// Verify edited message with media (including caption removal!) does NOT trigger getFile
	// and still emits an empty-body edit to clear stale text on the host.
	mock.pushUpdate(map[string]any{
		"edited_message": map[string]any{
			"message_id":        2001,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"edit_date":         time.Now().Unix() + 2,
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Parity Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"document":          map[string]any{"file_id": "edited-doc-do-not-download", "file_name": "edit.bin"},
		},
	})
	time.Sleep(400 * time.Millisecond)

	mock.mu.Lock()
	chatActions := append([]string(nil), mock.chatActions...)
	getFileCalls := append([]string(nil), mock.getFileCalls...)
	mock.mu.Unlock()
	if !slices.Contains(chatActions, "typing") {
		t.Fatalf("expected event-driven onTurnEvent to emit sendChatAction(typing), got %v", chatActions)
	}
	for _, fid := range getFileCalls {
		if fid == "quoted-doc-do-not-download" || fid == "edited-doc-do-not-download" {
			t.Fatalf("unexpected media re-download getFile(%q) for quoted/edited message", fid)
		}
	}

	// 2. Approval card dynamic code fence + 32 KiB UTF-8 byte budget + unauthorized actor rejection + requester approval!
	mock.pushUpdate(map[string]any{
		"message": map[string]any{
			"message_id":        2002,
			"message_thread_id": topicID,
			"is_topic_message":  true,
			"date":              time.Now().Unix(),
			"chat":              map[string]any{"id": chatID, "type": "supergroup", "is_forum": true, "title": "Parity Group"},
			"from":              map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver", "username": "driver_user"},
			"text":              "@mock_e2e_bot ASK_APPROVAL",
			"entities":          mention,
		},
	})
	promptMsg := mock.waitSent(t, 15*time.Second, func(s mockTelegramSent) bool {
		return strings.Contains(s.Markdown, "Run command") && s.ReplyMarkup != nil
	})
	if !strings.Contains(promptMsg.Markdown, "````\nrm -rf *.log *.tmp") {
		t.Fatalf("expected approval body wrapped in 4-backtick code fence, got:\n%s", promptMsg.Markdown)
	}
	if len(promptMsg.Markdown) > 32768 {
		t.Fatalf("approval card Markdown exceeded 32 KiB UTF-8 byte budget: %d bytes", len(promptMsg.Markdown))
	}
	if !utf8.ValidString(promptMsg.Markdown) {
		t.Fatalf("clipped CJK approval card Markdown is not valid UTF-8")
	}
	if !strings.Contains(promptMsg.Markdown, "[edit_seen]") {
		t.Fatalf("expected empty-body caption-removal edit to be delivered to host and visible via bcc message check (edit_of=); got:\n%s", promptMsg.Markdown[:min(len(promptMsg.Markdown), 200)])
	}
	// Extract first button callback_data.
	rows, _ := promptMsg.ReplyMarkup["inline_keyboard"].([]any)
	firstRow, _ := rows[0].([]any)
	firstBtn, _ := firstRow[0].(map[string]any)
	cbData, _ := firstBtn["callback_data"].(string)
	if !strings.HasPrefix(cbData, "bcn:") {
		t.Fatalf("unexpected callback_data: %q", cbData)
	}

	// Unauthorized actor click -> must alert and keep prompt active.
	mock.pushUpdate(map[string]any{
		"callback_query": map[string]any{
			"id":   "cb-unauth-1",
			"from": map[string]any{"id": 999999, "is_bot": false, "first_name": "Stranger"},
			"data": cbData,
			"message": map[string]any{
				"message_id":        promptMsg.MessageID,
				"message_thread_id": topicID,
				"chat":              map[string]any{"id": chatID, "type": "supergroup"},
			},
		},
	})
	deadline = time.Now().Add(10 * time.Second)
	var sawAlert bool
	for time.Now().Before(deadline) {
		mock.mu.Lock()
		for _, ac := range mock.answeredCallbacks {
			if ac["callback_query_id"] == "cb-unauth-1" && ac["show_alert"] == true {
				sawAlert = true
				break
			}
		}
		mock.mu.Unlock()
		if sawAlert {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if !sawAlert {
		t.Fatal("expected unauthorized actor callback to receive show_alert=true")
	}

	// Authorized requester click -> resolves cleanly & clears inline keyboard.
	mock.pushUpdate(map[string]any{
		"callback_query": map[string]any{
			"id":   "cb-auth-1",
			"from": map[string]any{"id": 777001, "is_bot": false, "first_name": "Driver"},
			"data": cbData,
			"message": map[string]any{
				"message_id":        promptMsg.MessageID,
				"message_thread_id": topicID,
				"chat":              map[string]any{"id": chatID, "type": "supergroup"},
			},
		},
	})
	deadline = time.Now().Add(10 * time.Second)
	var sawEdited bool
	for time.Now().Before(deadline) {
		mock.mu.Lock()
		for _, ed := range mock.edited {
			if ed.MessageID == promptMsg.MessageID {
				sawEdited = true
				break
			}
		}
		mock.mu.Unlock()
		if sawEdited {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if !sawEdited {
		t.Fatal("expected authorized approval click to edit prompt message and clear keyboard")
	}
	_ = node.Stop()

	// 3. 401 Unauthorized on getMe fails fast (<5s) instead of waiting 60s startup timeout.
	badHome := filepath.Join(tmp, "home-401")
	installPluginZip(t, bcnBin, badHome, tgZip)
	installPluginZip(t, bcnBin, badHome, harnZip)
	patchReceiptOverrides(t, badHome, "channel-telegram", receiptOverrides{
		Network:      []string{"127.0.0.1"},
		PrivateHosts: []string{"127.0.0.1"},
	})
	badCfg := strings.ReplaceAll(cfgToml, mockToken, "900001:WRONG_REVOKED_TOKEN")
	if err := os.WriteFile(filepath.Join(badHome, "config.toml"), []byte(badCfg), 0o600); err != nil {
		t.Fatal(err)
	}
	start401 := time.Now()
	node401 := startBCNNode(t, bcnBin, badHome, nil, filepath.Join(tmp, "node-401.log"))
	defer func() { _ = node401.Stop() }()
	if _, err := node401.WaitEvent(8*time.Second, 0, func(ev auditEvent) bool {
		return ev.Type == "channel.start.failed"
	}); err != nil {
		t.Fatalf("expected 401 getMe to fail fast with channel.start.failed: %v", err)
	}
	if elapsed := time.Since(start401); elapsed > 10*time.Second {
		t.Fatalf("expected 401 getMe fast-fail, took %v", elapsed)
	}
}
