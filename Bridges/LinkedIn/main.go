package main

import (
	"cmp"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/google/uuid"
	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
	"go.mau.fi/util/jsontime"
	"io"
	"net/http"
	"net/url"
	"os"
	"slices"
	"strings"
	"time"
)

type session struct {
	Owner string              `json:"owner"`
	Jar   *li.StringCookieJar `json:"jar"`
}
type marker struct {
	Stamp, Older                string
	StartReached                bool
	Checked, HistoryAt, PhotoAt int64
	Catchup                     *struct{ Cursor string }
}
type request struct {
	Session       session
	Login         map[string]string
	Known         map[string]marker
	RefreshBefore int64
	Send          *struct {
		Target, Text, Kind, Anchor, Sender, Original string
		Remove                                       bool
		Time                                         int64
	}
}
type data map[string]any

func messages(items []li.Message, owner string) []data {
	out := []data{}
	for _, m := range items {
		if m.EntityURN.IsEmpty() || m.DeliveredAt.UnixMilli() <= 0 || m.MessageBodyRenderFormat == li.MessageBodyRenderFormatRecalled {
			continue
		}
		sender := m.Sender.EntityURN.ID()
		out = append(out, data{"id": m.EntityURN.String(), "at": m.DeliveredAt.UnixMilli(), "text": cmp.Or(m.Body.Text, m.Subject), "mine": sender == owner, "sender": sender})
	}
	return out
}
func project(c li.Conversation, me string) (data, string) {
	names := map[string]string{}
	title, peer, avatar, handle := "", "", "", ""
	for _, p := range c.ConversationParticipants {
		id := p.EntityURN.ID()
		if id == "" || id == me {
			continue
		}
		peer = id
		switch x := p.ParticipantType; {
		case x.Member != nil:
			m := x.Member
			name := strings.TrimSpace(m.FirstName.Text + " " + m.LastName.Text)
			if u, e := url.Parse(m.ProfileURL); e == nil && strings.HasPrefix(u.Path, "/in/") {
				handle = strings.Trim(u.Path[4:], "/")
			}
			names[id] = cmp.Or(name, handle, "LinkedIn member")
			if img := m.ProfilePicture; img != nil {
				for _, a := range img.Artifacts {
					if a.Height >= 64 && a.Height <= 240 {
						avatar = img.RootURL + a.FileIdentifyingURLPathSegment
						break
					}
				}
			}
		case x.Organization != nil:
			names[id] = x.Organization.Name.Text
		case x.Custom != nil:
			names[id] = x.Custom.Name.Text
		default:
			names[id] = "LinkedIn member"
		}
		if title != "" {
			title += ", "
		}
		title += names[id]
	}
	group := c.GroupChat || len(names) > 1
	if group {
		peer = ""
		avatar = ""
		handle = ""
	}
	return data{"id": c.EntityURN.String(), "group": group, "members": names, "peer": peer, "title": cmp.Or(c.Title, title, "LinkedIn"), "username": handle, "messages": messages(c.Messages.Elements, me), "readOnly": c.State == li.ConversationStatePending || len(names) == 0}, avatar
}
func photo(ctx context.Context, raw string) string {
	req, err := http.NewRequestWithContext(ctx, "GET", raw, nil)
	if err != nil || req.URL.Scheme != "https" || !strings.HasSuffix(req.URL.Hostname(), ".licdn.com") || req.URL.User != nil || req.URL.Port() != "" {
		return ""
	}
	h := http.Client{Timeout: 3 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, e := h.Do(req)
	if e != nil {
		return ""
	}
	defer resp.Body.Close()
	b, e := io.ReadAll(io.LimitReader(resp.Body, 131073))
	if e != nil || len(b) > 131072 || http.DetectContentType(b) != "image/jpeg" {
		return ""
	}
	return base64.StdEncoding.EncodeToString(b)
}
func run(ctx context.Context, req request) (data, error) {
	s := req.Session
	if req.Login != nil {
		jar := li.NewEmptyStringCookieJar()
		for _, k := range []string{"li_at", "JSESSIONID", "liap", "bcookie", "bscookie", "lidc", "lang"} {
			if v := req.Login[k]; v != "" {
				jar.SetCookies(li.CookieBaseURL, []*http.Cookie{{Name: k, Value: strings.Trim(v, "\""), Path: "/", Secure: true}})
			}
		}
		s.Jar = jar
	}
	if s.Jar == nil {
		return data{"error": "login"}, nil
	}
	login := li.NewClient(ctx, li.NewURN(""), s.Jar, "", "", "", li.Handlers{})
	profile, e := login.GetCurrentUserProfile(ctx)
	if e != nil {
		return nil, e
	}
	owner := profile.MiniProfile.EntityURN.ID()
	if owner == "" || s.Owner != "" && owner != s.Owner {
		return data{"error": "login"}, nil
	}
	s.Owner = owner
	if req.Login != nil {
		return data{"session": s}, nil
	}
	cli := li.NewClient(ctx, li.NewURN(owner), s.Jar, "", "", "", li.Handlers{})
	if req.Send != nil {
		if req.Send.Target == "" || (req.Send.Kind != "react" && strings.TrimSpace(req.Send.Text) == "") || len([]rune(req.Send.Text)) > 4096 {
			return data{"error": "invalid"}, nil
		}
		a := req.Send
		if a.Kind != "" && a.Anchor == "" {
			return data{"error": "invalid"}, nil
		}
		var render []li.SendRenderContent
		switch a.Kind {
		case "react":
			react := cli.SendReaction
			if a.Remove {
				react = cli.RemoveReaction
			}
			if err := react(ctx, li.NewURN(a.Anchor), "❤️"); err != nil {
				return nil, err
			}
			return data{"ok": true}, nil
		case "reply":
			if a.Sender == "" || a.Time <= 0 {
				return data{"error": "invalid"}, nil
			}
			render = []li.SendRenderContent{{RepliedMessageContent: &li.SendRepliedMessage{
				OriginalSenderURN: li.NewURN(a.Sender).WithPrefix("urn:li:msg_messagingParticipant:urn:li:fsd_profile"),
				OriginalSendAt:    jsontime.UnixMilli{Time: time.UnixMilli(a.Time)}, OriginalMessageURN: li.NewURN(a.Anchor),
				MessageBody: li.AttributedText{Text: a.Original},
			}}}
		case "":
		default:
			return data{"error": "invalid"}, nil
		}
		result, err := cli.SendMessage(ctx, li.NewURN(a.Target), li.SendMessageBody{Text: a.Text}, render, uuid.NewString(), "")
		if err != nil {
			return nil, err
		}
		return data{"sent": result != nil && !result.Data.EntityURN.IsEmpty()}, nil
	}
	type job struct {
		c        li.Conversation
		row      data
		old      marker
		stamp    string
		priority int
		age      int64
		photo    string
	}
	var jobs []job
	rows := []data{}
	before := time.Now()
	seen := map[string]bool{}
	for {
		page, err := cli.GetConversationsUpdatedBefore(ctx, before)
		if err != nil {
			return nil, err
		}
		if page == nil {
			return data{"error": "offline"}, nil
		}
		next := before
		for _, c := range page.Elements {
			if !c.LastActivityAt.IsZero() && c.LastActivityAt.Before(next) {
				next = c.LastActivityAt.Time
			}
			id := c.EntityURN.String()
			if c.EntityURN.IsEmpty() || seen[id] {
				continue
			}
			seen[id] = true
			row, url := project(c, owner)
			rows = append(rows, row)
			old := req.Known[id]
			stamp := fmt.Sprint(c.LastActivityAt.UnixMilli())
			priority, age := 4, old.Checked
			switch {
			case old.Catchup != nil || old.Stamp != "" && old.Stamp != stamp:
				priority = 0
			case old.Stamp == "":
				priority = 1
			case old.Older != "":
				priority = 2
				age = old.HistoryAt
			case old.Checked < req.RefreshBefore:
				priority = 3
			}
			jobs = append(jobs, job{c, row, old, stamp, priority, age, url})
		}
		if len(page.Elements) == 0 || len(page.Elements) < 20 && page.Metadata.NextCursor == "" {
			break
		}
		if !next.Before(before) {
			return data{"error": "offline"}, nil
		}
		before = next
	}
	slices.SortStableFunc(jobs, func(a, b job) int { return cmp.Or(cmp.Compare(a.priority, b.priority), cmp.Compare(a.age, b.age)) })
	for _, j := range jobs[:min(12, len(jobs))] {
		if j.priority == 4 {
			break
		}
		cursor := ""
		if j.priority == 2 {
			cursor = j.old.Older
		} else if j.old.Catchup != nil && j.old.Stamp == j.stamp {
			cursor = j.old.Catchup.Cursor
		}
		var p *li.CollectionResponse[li.MessageMetadata, li.Message]
		if cursor != "" {
			p, e = cli.GetMessagesWithPrevCursor(ctx, j.c.EntityURN, cursor, 50)
		} else {
			p, e = cli.GetMessagesBefore(ctx, j.c.EntityURN, time.Now(), 50)
		}
		if e != nil {
			return nil, e
		}
		if p == nil {
			continue
		}
		items := messages(p.Elements, owner)
		next := p.Metadata.PrevCursor
		if len(p.Elements) == 0 {
			next = ""
		}
		if next != "" && cursor == next {
			continue
		}
		if j.priority == 2 {
			j.row["history"] = data{"from": cursor, "next": next, "items": items}
		} else if cursor != "" {
			j.row["backfill"] = items
			j.row["cursor"] = next
		} else {
			if len(items) == 0 && len(j.c.Messages.Elements) > 0 {
				continue
			}
			j.row["messages"] = items
			j.row["stamp"] = j.stamp
			j.row["cursor"] = next
			j.row["complete"] = next == ""
		}
	}
	pictures, stop := context.WithTimeout(ctx, 7*time.Second)
	defer stop()
	count := 0
	for _, j := range jobs {
		if j.photo != "" && j.old.PhotoAt < req.RefreshBefore-6*86400000 && count < 10 && pictures.Err() == nil {
			if a := photo(pictures, j.photo); a != "" {
				j.row["avatar"] = a
			}
			count++
		}
	}
	return data{"owner": owner, "chats": rows, "session": s, "complete": true}, nil
}
func main() {
	ctx, stop := context.WithTimeout(context.Background(), 62*time.Second)
	defer stop()
	var req request
	if json.NewDecoder(os.Stdin).Decode(&req) != nil {
		return
	}
	out, err := run(ctx, req)
	if err != nil {
		code := "offline"
		var resp *li.ResponseError
		if errors.As(err, &resp) {
			switch resp.StatusCode {
			case 401, 403, 999:
				code = "login"
			case 429:
				code = "limited"
			}
		}
		out = data{"error": code}
	}
	json.NewEncoder(os.Stdout).Encode(out)
}
