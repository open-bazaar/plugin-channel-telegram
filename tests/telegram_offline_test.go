package telegram_test

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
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
}

type mockTelegramServer struct {
	token string
	srv   *httptest.Server

	mu            sync.Mutex
	nextUpdateID  int64
	nextMessageID int64
	updates       []map[string]any
	updateNotify  chan struct{}
	sent          []mockTelegramSent
	files         map[string][]byte
	inject409Once bool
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
	packagePluginDir(t, filepath.Join("fixtures", "harness"), harnessZip)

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
			evs, _ := node.eventsSince(0)
			t.Logf("audit events (%d): %+v\nnode log:\n%s", len(evs), evs, node.LogText())
		}
		_ = node.Stop()
	}()

	// 1. Verify connected event with mock bot identity.
	connected, err := node.waitEvent(20*time.Second, 0, func(ev auditEvent) bool {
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
		pending, _ = node.listPendingReviews(agentID)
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
