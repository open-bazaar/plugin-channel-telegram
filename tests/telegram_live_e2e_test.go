package telegram_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/open-bazaar/test-bazaar-plugin/pkg/bcnacceptance"
	"github.com/open-bazaar/test-bazaar-plugin/pkg/channeltest"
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

func (in *tgInbox) poll(ctx context.Context) error {
	params := map[string]any{"timeout": 0, "allowed_updates": []string{"message"}}
	if in.hasOff {
		params["offset"] = in.offset
	}
	raw, err := in.bot.call(ctx, "getUpdates", params)
	if err != nil {
		return err
	}
	var updates []struct {
		UpdateID int64          `json:"update_id"`
		Message  map[string]any `json:"message"`
	}
	if err := json.Unmarshal(raw, &updates); err != nil {
		return err
	}
	for _, u := range updates {
		in.offset = u.UpdateID + 1
		in.hasOff = true
		if u.Message != nil {
			in.messages = append(in.messages, u.Message)
		}
	}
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
		if val["type"] == "mention" {
			if label := flattenRich(val["text"]); label != "" {
				return label
			}
			username, _ := val["username"].(string)
			if username != "" {
				return "@" + strings.TrimPrefix(username, "@")
			}
			return ""
		}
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
	channeltest.Run(t, "acceptance.json", func(t *testing.T) channeltest.Driver {
		v := channeltest.RequireEnv(t, "TELEGRAM_TEST_BOT_TOKEN", "TELEGRAM_DRIVER_BOT_TOKEN", "TELEGRAM_TEST_CHAT_ID", "TELEGRAM_TEST_TOPIC_ID")
		chatID, err := strconv.ParseInt(v[2], 10, 64)
		if err != nil {
			t.Fatal(err)
		}
		topicID, err := strconv.ParseInt(v[3], 10, 64)
		if err != nil {
			t.Fatal(err)
		}
		tested, driver := newTGBot(v[0]), newTGBot(v[1])
		raw, err := tested.call(context.Background(), "getMe", map[string]any{})
		if err != nil {
			t.Fatal(err)
		}
		var me struct {
			ID       int64  `json:"id"`
			Username string `json:"username"`
		}
		if err := json.Unmarshal(raw, &me); err != nil {
			t.Fatal(err)
		}
		mention := "@" + me.Username
		target := func(topic int64) channeltest.Target {
			return channeltest.Target{
				ID:              fmt.Sprintf("%d:%d", chatID, topic),
				ProviderThread:  fmt.Sprintf("telegram:%d:%d:%d", me.ID, chatID, topic),
				ConversationKey: fmt.Sprintf("[%d, %d]", chatID, topic),
			}
		}
		inbox := &tgInbox{bot: driver}
		if err := inbox.skipBacklog(context.Background()); err != nil {
			t.Fatal(err)
		}
		sent := map[int64][]int64{}
		normalize := func(m map[string]any) channeltest.Message {
			out := channeltest.Message{ID: strconv.FormatInt(mapInt64(m, "message_id"), 10), Text: visibleTelegramText(m), ReplyTo: strconv.FormatInt(mapInt64(nestedMap(m, "reply_to_message"), "message_id"), 10), FromTested: mapInt64(nestedMap(m, "from"), "id") == me.ID, Receipt: m}
			if doc := nestedMap(m, "document"); doc != nil {
				out.Attachments = []channeltest.Attachment{{Kind: "file", Receipt: fmt.Sprint(doc["file_id"])}}
			}
			return out
		}
		d := channeltest.Driver{Name: "telegram", Identity: strconv.FormatInt(me.ID, 10), Secret: v[0], SecretOption: "token", SecretEnv: "TELEGRAM_TEST_BOT_TOKEN", Root: target(0), Topic: target(topicID), DM: channeltest.Target{ID: "dm"}}
		d.Send = func(ctx context.Context, to channeltest.Target, out channeltest.Outgoing) (channeltest.Message, error) {
			var msg map[string]any
			var err error
			text := out.Text
			var destination any = chatID
			thread := int64(0)
			if to.ID == "dm" {
				destination = mention
			} else {
				text = mention + " " + text
				_, tail, _ := strings.Cut(to.ID, ":")
				thread, _ = strconv.ParseInt(tail, 10, 64)
			}
			if out.File != nil {
				msg, err = driver.sendDocument(ctx, chatID, thread, text, out.File.Name, out.File.Data)
			} else {
				params := map[string]any{"chat_id": destination, "text": text}
				if thread > 0 {
					params["message_thread_id"] = thread
				}
				if out.ReplyTo != "" {
					id, _ := strconv.ParseInt(out.ReplyTo, 10, 64)
					params["reply_parameters"] = map[string]any{"message_id": id}
				}
				var raw json.RawMessage
				raw, err = driver.call(ctx, "sendMessage", params)
				if err == nil {
					err = json.Unmarshal(raw, &msg)
				}
			}
			if err != nil {
				return channeltest.Message{}, err
			}
			cid := mapInt64(nestedMap(msg, "chat"), "id")
			sent[cid] = append(sent[cid], mapInt64(msg, "message_id"))
			return normalize(msg), nil
		}
		d.Messages = func(ctx context.Context, to channeltest.Target) ([]channeltest.Message, error) {
			if err := inbox.poll(ctx); err != nil {
				return nil, err
			}
			out := []channeltest.Message{}
			for _, m := range inbox.messages {
				c := nestedMap(m, "chat")
				if to.ID == "dm" {
					if c["type"] != "private" {
						continue
					}
				} else {
					if mapInt64(c, "id") != chatID || target(mapInt64(m, "message_thread_id")).ID != to.ID {
						continue
					}
				}
				out = append(out, normalize(m))
			}
			return out, nil
		}
		d.Download = func(ctx context.Context, a channeltest.Attachment) ([]byte, error) {
			return driver.download(ctx, a.Receipt.(string))
		}
		d.CreateTopic = func(ctx context.Context, text string) (channeltest.Target, error) {
			_, err := d.Send(ctx, d.Topic, channeltest.Outgoing{Text: text})
			return d.Topic, err
		}
		d.Edit = func(ctx context.Context, to channeltest.Target, m channeltest.Message, text string) error {
			id, _ := strconv.ParseInt(m.ID, 10, 64)
			_, err := driver.call(ctx, "editMessageText", map[string]any{"chat_id": chatID, "message_id": id, "text": mention + " " + text})
			return err
		}
		d.Interrupt = func(ctx context.Context, _ *bcnacceptance.RunningBCN) (func(), error) {
			ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
			defer cancel()
			_, _ = tested.call(ctx, "getUpdates", map[string]any{"timeout": 10})
			return nil, nil
		}
		d.Close = func() {
			for cid, ids := range sent {
				_, _ = driver.call(context.Background(), "deleteMessages", map[string]any{"chat_id": cid, "message_ids": ids})
			}
			received := map[int64][]int64{}
			for _, m := range inbox.messages {
				if mapInt64(nestedMap(m, "from"), "id") == me.ID {
					cid := mapInt64(nestedMap(m, "chat"), "id")
					received[cid] = append(received[cid], mapInt64(m, "message_id"))
				}
			}
			for cid, ids := range received {
				_, _ = tested.call(context.Background(), "deleteMessages", map[string]any{"chat_id": cid, "message_ids": ids})
			}
		}
		return d
	})
}
