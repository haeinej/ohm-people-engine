// A memory-only, read-only Mac adapter to the client used by mautrix-instagram.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/mautrix-meta/pkg/instameow"
	s "go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
	"go.mau.fi/mautrix-meta/pkg/messagix/cookies"
	"go.mau.fi/mautrix-meta/pkg/messagix/httpclient"
	"go.mau.fi/mautrix-meta/pkg/messagix/types"
)

type thread struct {
	Title                                                                      string
	Count, Text, Media, Reels, Posts, Stories, OtherShares, Captions, Previews int
	First, Last                                                                string
	Loaded, More                                                               bool
	id, cursor                                                                 string
	seen                                                                       map[string]bool
}

type report struct {
	Threads []*thread
	More    bool
	Error   string
	cursor  string
}

func (t *thread) add(page *s.SlideMessages) {
	if page == nil {
		return
	}
	for _, edge := range page.Edges {
		m := edge.Node
		if m == nil {
			continue
		}
		key := m.ID
		if key == "" {
			key = m.MessageID
		}
		if key == "" || t.seen[key] {
			continue
		}
		t.seen[key] = true
		t.Count++
		if m.TimestampMS.UnixMilli() > 0 {
			day := m.TimestampMS.Local().Format(time.DateOnly)
			if t.First == "" || day < t.First {
				t.First = day
			}
			if day > t.Last {
				t.Last = day
			}
		}
		switch c := m.Content.Content.(type) {
		case *s.MessageContentText:
			if c.TextBody != "" || m.TextBody != "" {
				t.Text++
			}
		case *s.MessageContentAudio, *s.MessageContentImage, *s.MessageContentVideo, *s.MessageContentMultiMedia:
			t.Media++
		case *s.MessageContentXMA:
			if c.XMA == nil {
				t.OtherShares++
				continue
			}
			x := c.XMA
			if x.CaptionBodyText != "" {
				t.Captions++
			}
			if (x.PreviewImage != nil && x.PreviewImage.URL != "") || (x.XMAPreviewImage != nil && x.XMAPreviewImage.URL != "") {
				t.Previews++
			}
			u, err := url.Parse(x.TargetURL)
			if err != nil || (u.Hostname() != "instagram.com" && !strings.HasSuffix(u.Hostname(), ".instagram.com")) {
				t.OtherShares++
				continue
			}
			switch {
			case strings.HasPrefix(u.Path, "/reel/"), strings.HasPrefix(u.Path, "/reels/"):
				t.Reels++
			case strings.HasPrefix(u.Path, "/p/"):
				t.Posts++
			case strings.HasPrefix(u.Path, "/stories/"):
				t.Stories++
			default:
				t.OtherShares++
			}
		}
	}
}

func (r *report) mailbox(edges s.Edged[s.Node[s.WrappedThreadInfo]]) {
	seen := map[string]bool{}
	for _, t := range r.Threads {
		seen[t.id] = true
	}
	for _, e := range edges.Edges {
		info := e.Node.AsIGDirectThread
		if info == nil || info.ID == "" || seen[info.ID] {
			continue
		}
		seen[info.ID] = true
		t := &thread{Title: info.ThreadTitle, id: info.ID, seen: map[string]bool{}}
		t.add(info.SlideMessages)
		r.Threads = append(r.Threads, t)
	}
	r.More = edges.PageInfo.HasNextPage && edges.PageInfo.EndCursor != "" && r.cursor != edges.PageInfo.EndCursor
	r.cursor = edges.PageInfo.EndCursor
}

var badResponse = errors.New("no data")

func (r *report) next(ctx context.Context, client *instameow.Client, index int) error {
	if index == -1 && r.More {
		resp, err := client.PaginateMailbox(ctx, s.MakePaginateMailboxRequest(client.GetOwnFBID(), r.cursor, "INBOX", nil))
		if err != nil {
			return err
		}
		if resp == nil || resp.Mailbox == nil {
			return badResponse
		}
		r.mailbox(resp.Mailbox.ThreadsByFolder)
		return nil
	}
	if index < 0 || index >= len(r.Threads) {
		return badResponse
	}
	t := r.Threads[index]
	var page *s.SlideMessages
	if !t.Loaded {
		resp, err := client.GetThread(ctx, s.MakeGetThreadInfoRequest(t.id))
		if err != nil {
			return err
		}
		if resp == nil || resp.ThreadInfo.AsIGDirectThread == nil {
			return badResponse
		}
		page = resp.ThreadInfo.AsIGDirectThread.SlideMessages
	} else if t.More {
		resp, err := client.PaginateMessages(ctx, &s.PaginateMessagesRequest{ThreadID: t.id, AfterCursor: &t.cursor, FirstN: 20, InitialMessagePageCount: 20})
		if err != nil {
			return err
		}
		if resp == nil || resp.ThreadInfo.AsIGDirectThread == nil {
			return badResponse
		}
		page = resp.ThreadInfo.AsIGDirectThread.Messages
	}
	if page == nil {
		return badResponse
	}
	t.add(page)
	t.Loaded = true
	t.More = page.PageInfo.HasNextPage && page.PageInfo.EndCursor != "" && page.PageInfo.EndCursor != t.cursor
	t.cursor = page.PageInfo.EndCursor
	return nil
}

func problem(err error) string {
	switch {
	case errors.Is(err, httpclient.ErrRateLimited):
		return "Instagram 요청 한도에 도달했어요. 잠시 후 다시 연결해 주세요."
	case errors.Is(err, httpclient.ErrChallengeRequired), errors.Is(err, httpclient.ErrCheckpointRequired), errors.Is(err, httpclient.ErrConsentRequired):
		return "Instagram에서 계정 확인을 마친 후 다시 연결해 주세요."
	case errors.Is(err, httpclient.ErrTokenInvalidated):
		return "Instagram 로그인이 만료됐어요. 다시 연결해 주세요."
	case errors.Is(err, context.DeadlineExceeded):
		return "Instagram 응답 시간이 초과됐어요."
	case errors.Is(err, badResponse):
		return "이 페이지의 데이터를 확인할 수 없어요."
	default:
		return "Instagram에서 데이터를 읽지 못했어요. 앱에서 로그인 상태를 확인해 주세요."
	}
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == "sync" {
		syncInbox()
		return
	}
	in := bufio.NewScanner(os.Stdin)
	out := json.NewEncoder(os.Stdout)
	defer func() {
		if recover() != nil {
			out.Encode(report{Error: "응답 형식을 읽을 수 없어요."})
		}
	}()
	var session map[cookies.MetaCookieName]string
	if !in.Scan() || json.Unmarshal(in.Bytes(), &session) != nil {
		return
	}
	jar := &cookies.Cookies{Platform: types.Instagram}
	jar.UpdateValues(session)
	if len(jar.GetMissingCookieNames()) > 0 {
		out.Encode(report{Error: "Instagram 로그인 후 다시 시도하세요."})
		return
	}
	client := instameow.NewClient(instameow.ClientParams{Cookies: jar, Log: zerolog.Nop(), DisableTyping: true})
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	user, box, err := client.LoadIndex(ctx)
	cancel()
	if err != nil {
		out.Encode(report{Error: problem(err)})
		return
	}
	if user == nil || user.ID != session[cookies.IGCookieDSUserID] || box == nil || client.GetOwnFBID() == 0 {
		out.Encode(report{Error: "계정을 확인할 수 없어요."})
		return
	}
	result := report{Threads: []*thread{}}
	result.mailbox(box.ThreadsByFolder)
	for out.Encode(result) == nil && in.Scan() {
		var index int
		if json.Unmarshal(in.Bytes(), &index) != nil {
			return
		}
		ctx, cancel := context.WithTimeout(context.Background(), 35*time.Second)
		err = result.next(ctx, client, index)
		cancel()
		if err != nil {
			result.Error = problem(err)
			out.Encode(result)
			return
		}
	}
}
