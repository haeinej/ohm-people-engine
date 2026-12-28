package main

import (
	"cmp"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-meta/pkg/instameow"
	s "go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/methods"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

type marker struct {
	Older              string
	StartReached       bool
	HistoryAt, PhotoAt int64
	Catchup            *struct{ Cursor string }
	Stamp              string
	Checked            int64
}
type pollRequest struct {
	Send *struct {
		Target, Text, Kind, Anchor, Sender, Original string
		Remove                                       bool
		Time                                         int64
	}
	Session       map[cookies.MetaCookieName]string
	Known         map[string]marker
	RefreshBefore int64
}
type reaction struct {
	Emoji  string `json:"emoji"`
	Count  int    `json:"count"`
	Chosen bool   `json:"chosen"`
}
type entry struct {
	Reactions []reaction `json:"reactions,omitempty"`
	Pinned    bool       `json:"pinned,omitempty"`
	ID        string     `json:"id"`
	Sender    string     `json:"sender"`
	At        int64      `json:"at"`
	Text      string     `json:"text"`
	Mine      bool       `json:"mine"`
	Reply     string     `json:"reply"`
}
type historyPage struct {
	From  string  `json:"from"`
	Next  string  `json:"next"`
	Items []entry `json:"items"`
}
type inboxRow struct {
	History  *historyPage `json:"history,omitempty"`
	Username string       `json:"username"`
	imageURL string
	Avatar   *string           `json:"avatar,omitempty"`
	Cursor   string            `json:"cursor,omitempty"`
	Backfill *[]entry          `json:"backfill,omitempty"`
	ID       string            `json:"id"`
	Title    string            `json:"title"`
	Peer     string            `json:"peer"`
	Members  map[string]string `json:"members"`
	Group    bool              `json:"group"`
	Messages []entry           `json:"messages"`
	Stamp    string            `json:"stamp,omitempty"`
	Complete bool              `json:"complete"`
}

func decimal(n int64) string {
	if n == 0 {
		return ""
	}
	return strconv.FormatInt(n, 10)
}

func convert(t *s.ThreadInfo, own int64) inboxRow {
	row := inboxRow{ID: t.ID, Title: t.ThreadTitle, Group: t.IsGroup || t.ThreadSubtype == s.ThreadSubtypeGroup, Members: map[string]string{}, Messages: []entry{}}
	for _, u := range t.Users {
		if u == nil || u.InteropMessagingUserFBID == 0 || u.InteropMessagingUserFBID == own {
			continue
		}
		id := decimal(u.InteropMessagingUserFBID)
		row.Members[id] = cmp.Or(u.FullName, u.Username)
		if !row.Group {
			row.Peer = id
			row.Username = u.Username
			row.imageURL = u.ProfilePicURL
			row.Title = cmp.Or(row.Title, row.Members[id])
		}
	}
	if len(row.Members) > 1 {
		row.Group = true
		row.Peer = ""
	}
	if row.Group {
		row.Username = ""
		row.imageURL = t.ThreadImageURL
	}
	if t.SlideMessages == nil {
		return row
	}
	for _, e := range t.SlideMessages.Edges {
		m := e.Node
		if m == nil || m.TimestampMS.UnixMilli() <= 0 || m.ExpirationTimestampMS.UnixMilli() > 0 || m.ViewExpirationTimestampMS.UnixMilli() > 0 || strings.Contains(m.ContentType, "RAVEN") {
			continue
		}
		id := cmp.Or(m.MessageID, m.ID)
		if id == "" {
			continue
		}
		text := m.TextBody
		switch c := m.Content.Content.(type) {
		case *s.MessageContentRavenImage, *s.MessageContentRavenVideo:
			continue
		case *s.MessageContentText:
			text = cmp.Or(c.TextBody, text)
		case *s.MessageContentXMA:
			if c.XMA != nil {
				text = cmp.Or(text, c.XMA.CaptionBodyText)
			}
		}
		item := entry{ID: id, Sender: decimal(m.SenderFBID), At: m.TimestampMS.UnixMilli(), Text: text, Mine: m.SenderFBID == own, Reply: m.RepliedToMessageID, Pinned: m.IsPinned}
		heart := reaction{Emoji: "❤"}
		for _, r := range m.Reactions {
			if r != nil && (r.Reaction == "❤" || r.Reaction == "❤️") {
				heart.Count++
				heart.Chosen = heart.Chosen || r.SenderFBID == own
			}
		}
		if heart.Count > 0 {
			item.Reactions = []reaction{heart}
		}
		row.Messages = append(row.Messages, item)
	}
	return row
}

// Only fetch public thumbnails from the platform CDN. Never forward cookies.
func thumbnail(ctx context.Context, raw string) *string {
	empty := ""
	if raw == "" {
		return &empty
	}
	req, err := http.NewRequestWithContext(ctx, "GET", raw, nil)
	if err != nil || req.URL.Scheme != "https" || req.URL.User != nil || req.URL.Port() != "" {
		return nil
	}
	host := req.URL.Hostname()
	if !strings.HasSuffix(host, ".cdninstagram.com") && !strings.HasSuffix(host, ".fbcdn.net") {
		return nil
	}
	client := http.Client{Timeout: 3 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return nil
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, 131073))
	if err != nil || len(data) > 131072 || http.DetectContentType(data) != "image/jpeg" {
		return &empty
	}
	result := base64.StdEncoding.EncodeToString(data)
	return &result
}

func textRequest(target, text string) *s.SendTextRequest {
	attr := "igd_web_chat_tab:in_thread"
	return &s.SendTextRequest{IGThreadIGID: &target, Text: s.SensitiveString{Value: text},
		OfflineThreadingID: decimal(methods.GenerateEpochID()), SendAttribution: &attr,
		Mentions: []s.InputMention{}, MentionedUserIDs: []string{}, Commands: []s.InputCommand{}}
}

const (
	inboxPage   = 50
	messagePage = 100
	batchSize   = 26
)

func readInbox(ctx context.Context, req pollRequest) (map[string]any, error) {
	stopHistory := time.Now().Add(51 * time.Second)
	jar := &cookies.Cookies{Platform: types.Instagram}
	jar.UpdateValues(req.Session)
	if len(jar.GetMissingCookieNames()) > 0 {
		return nil, httpclient.ErrTokenInvalidated
	}
	client := instameow.NewClient(instameow.ClientParams{Cookies: jar, Log: zerolog.Nop(), DisableTyping: true})
	user, box, err := client.LoadIndex(ctx)
	if err != nil {
		return nil, err
	}
	own := client.GetOwnFBID()
	if user == nil || user.ID != req.Session[cookies.IGCookieDSUserID] || own == 0 {
		return nil, httpclient.ErrTokenInvalidated
	}
	if req.Send != nil {
		send := req.Send
		if send.Target == "" || ((send.Kind == "" || send.Kind == "reply") && strings.TrimSpace(send.Text) == "") || len([]rune(send.Text)) > 1000 {
			return nil, badResponse
		}
		detail, err := client.GetThread(ctx, s.MakeGetThreadInfoRequest(send.Target))
		if err != nil {
			return nil, err
		}
		if detail == nil || detail.ThreadInfo.AsIGDirectThread == nil || detail.ThreadInfo.AsIGDirectThread.ID != send.Target {
			return nil, badResponse
		}
		if send.Kind == "pinChat" || send.Kind == "unpinChat" {
			pin := send.Kind == "pinChat"
			result, err := client.PinThread(ctx, &s.PinThreadRequest{ThreadID: send.Target, Pin: pin})
			if err != nil {
				return nil, err
			}
			return map[string]any{"ok": result != nil && result.Data.ThreadID == send.Target && result.Data.IsPin == pin}, nil
		}
		if send.Kind != "" && send.Anchor == "" {
			return nil, badResponse
		}
		request := textRequest(send.Target, send.Text)
		switch send.Kind {
		case "pin", "unpin":
			params := &s.PinMessageRequest{ThreadID: send.Target, MessageID: send.Anchor}
			var pins s.PinMessageResponseData
			if send.Kind == "pin" {
				no := false
				params.ShouldReplaceOldestPin = &no
				result, err := client.PinMessage(ctx, params)
				if err != nil || result == nil {
					return nil, badResponse
				}
				pins = result.Data
			} else {
				result, err := client.UnpinMessage(ctx, params)
				if err != nil || result == nil {
					return nil, badResponse
				}
				pins = result.Data
			}
			found := slices.ContainsFunc(pins.PinnedMessages, func(pin s.PinnedMessage) bool { return pin.MessageID == send.Anchor })
			return map[string]any{"ok": pins.ID == send.Target && found == (send.Kind == "pin")}, nil
		case "react":
			status := s.ReactionStatusCreated
			if send.Remove {
				status = s.ReactionStatusDeleted
			}
			result, err := client.SendReaction(ctx, &s.CreateReactionRequest{Input: s.ReactionInput{
				ThreadID: send.Target, MessageID: send.Anchor, Emoji: "❤️", ReactionStatus: status,
			}})
			if err != nil {
				return nil, err
			}
			return map[string]any{"ok": result != nil && result.Message.ID != ""}, nil
		case "reply":
			request.ReplyToMessageID = &send.Anchor
		case "":
		default:
			return nil, badResponse
		}
		result, err := client.SendMessage(ctx, request)
		if err != nil {
			return nil, err
		}
		return map[string]any{"sent": result != nil && cmp.Or(result.Message.MessageID, result.Message.ID) != ""}, nil
	}
	if box == nil {
		return nil, badResponse
	}
	page := box.ThreadsByFolder
	seen := map[string]bool{}
	cursors := map[string]bool{}
	var rows []inboxRow
	type task struct {
		index, priority int
		checked         int64
		stamp           string
	}
	var tasks, history []task
	for {
		for _, edge := range page.Edges {
			t := edge.Node.AsIGDirectThread
			if t == nil || t.ID == "" || seen[t.ID] {
				continue
			}
			seen[t.ID] = true
			row := convert(t, own)
			stamp := strconv.FormatInt(t.LastActivityTimestampMS.UnixMilli(), 10)
			if len(row.Messages) > 0 {
				stamp += "/" + row.Messages[0].ID
			}
			old, exists := req.Known[t.ID]
			priority := 0
			if !exists || old.Stamp == "" {
				priority = 1
			} else if old.Stamp == stamp {
				priority = 2
			}
			if old.Catchup != nil {
				priority = 0
			}
			if priority != 2 || old.Checked < req.RefreshBefore || (!old.StartReached && old.Older == "") {
				tasks = append(tasks, task{len(rows), priority, old.Checked, stamp})
			}
			if old.Older != "" {
				history = append(history, task{len(rows), 3, old.HistoryAt, stamp})
			}
			rows = append(rows, row)
		}
		if !page.PageInfo.HasNextPage {
			break
		}
		cursor := page.PageInfo.EndCursor
		if cursor == "" || cursors[cursor] {
			return nil, badResponse
		}
		cursors[cursor] = true
		q := s.MakePaginateMailboxRequest(own, cursor, "INBOX", nil)
		q.Count = inboxPage
		resp, err := client.PaginateMailbox(ctx, q)
		if err != nil {
			return nil, err
		}
		if resp == nil || resp.Mailbox == nil {
			return nil, badResponse
		}
		page = resp.Mailbox.ThreadsByFolder
	}
	slices.SortStableFunc(tasks, func(a, b task) int {
		return cmp.Or(cmp.Compare(a.priority, b.priority), cmp.Compare(a.checked, b.checked))
	})
	slices.SortStableFunc(history, func(a, b task) int { return cmp.Compare(a.checked, b.checked) })
	// A first page can be much larger than a continuation page.
	reserve := batchSize / 2
	if slices.ContainsFunc(tasks, func(t task) bool { return t.priority == 1 }) {
		reserve = 6
	}
	split := min(len(tasks), batchSize-min(reserve, len(history)))
	jobs := append(slices.Clone(tasks[:split]), history...)
	jobs = append(jobs, tasks[split:]...)
	// Once the directory is complete, save successful pages even when the
	// remaining work must wait. Long conversations rejoin the back of the queue.
	limited := 0
	for i := 0; i < len(jobs) && i < batchSize && time.Now().Before(stopHistory); i++ {
		job := jobs[i]
		row := &rows[job.index]
		old := req.Known[row.ID]
		if job.priority == 3 && row.Complete {
			continue
		}
		if job.priority == 3 || (old.Catchup != nil && old.Stamp == job.stamp) {
			cursor := old.Older
			if row.History != nil {
				cursor = row.History.Next
			}
			if job.priority != 3 {
				cursor = old.Catchup.Cursor
			}
			resp, err := client.PaginateMessages(ctx, &s.PaginateMessagesRequest{ThreadID: row.ID, AfterCursor: &cursor, FirstN: messagePage, InitialMessagePageCount: messagePage})
			if errors.Is(err, httpclient.ErrRateLimited) {
				limited = 1800
				break
			}
			if err != nil {
				return nil, err
			}
			if resp == nil || resp.ThreadInfo.AsIGDirectThread == nil || (resp.ThreadInfo.AsIGDirectThread.ID != "" && resp.ThreadInfo.AsIGDirectThread.ID != row.ID) {
				continue
			}
			page := resp.ThreadInfo.AsIGDirectThread.Messages
			if page == nil {
				continue
			}
			items := convert(&s.ThreadInfo{SlideMessages: page}, own).Messages
			next := ""
			if page.PageInfo.HasNextPage {
				next = page.PageInfo.EndCursor
				if next == "" || next == cursor {
					continue
				}
			}
			if job.priority == 3 {
				if row.History == nil {
					row.History = &historyPage{From: cursor}
				}
				if next != "" && next == row.History.From {
					continue
				}
				row.History.Next = next
				row.History.Items = append(row.History.Items, items...)
				if next != "" {
					jobs = append(jobs, job)
				}
			} else {
				row.Backfill = &items
				row.Cursor = next
			}
			continue
		}
		query := s.MakeGetThreadInfoRequest(row.ID)
		query.InitialMessagePageCount = messagePage
		detail, err := client.GetThread(ctx, query)
		if errors.Is(err, httpclient.ErrRateLimited) {
			limited = 1800
			break
		}
		if err != nil {
			return nil, err
		}
		if detail == nil {
			continue
		}
		t := detail.ThreadInfo.AsIGDirectThread
		if t == nil || t.ID != row.ID || t.SlideMessages == nil {
			continue
		}
		full := convert(t, own)
		full.Stamp = job.stamp
		full.Complete = !t.SlideMessages.PageInfo.HasNextPage
		if !full.Complete {
			full.Cursor = t.SlideMessages.PageInfo.EndCursor
		}
		full.Title = cmp.Or(full.Title, row.Title)
		full.Username = cmp.Or(full.Username, row.Username)
		full.imageURL = cmp.Or(full.imageURL, row.imageURL)
		*row = full
	}
	photos, stop := context.WithTimeout(ctx, 8*time.Second)
	defer stop()
	count := 0
	for i := range rows {
		row := &rows[i]
		if req.Known[row.ID].PhotoAt >= req.RefreshBefore-6*86400000 {
			continue
		}
		if limited > 0 || count >= 24 || photos.Err() != nil {
			break
		}
		row.Avatar = thumbnail(photos, row.imageURL)
		if row.imageURL != "" {
			count++
		}
	}
	return map[string]any{"owner": user.ID, "session": jar.GetAll(), "chats": rows, "complete": true, "limited": limited}, nil
}

func syncInbox() {
	out := json.NewEncoder(os.Stdout)
	defer func() {
		if recover() != nil {
			out.Encode(map[string]string{"error": "offline"})
		}
	}()
	var req pollRequest
	if json.NewDecoder(os.Stdin).Decode(&req) != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 65*time.Second)
	defer cancel()
	result, err := readInbox(ctx, req)
	if err == nil {
		out.Encode(result)
		return
	}
	code := "offline"
	switch {
	case errors.Is(err, httpclient.ErrRateLimited):
		code = "limited"
	case errors.Is(err, httpclient.ErrTokenInvalidated), errors.Is(err, httpclient.ErrChallengeRequired), errors.Is(err, httpclient.ErrCheckpointRequired), errors.Is(err, httpclient.ErrConsentRequired):
		code = "login"
	}
	out.Encode(map[string]string{"error": code})
}
