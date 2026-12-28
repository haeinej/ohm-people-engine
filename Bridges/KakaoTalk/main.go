package main

import (
	"bufio"
	"cmp"
	"context"

	"encoding/json"
	"errors"
	"fmt"
	"github.com/frrad/mooo/internal/authstate"
	"github.com/frrad/mooo/internal/client"
	"github.com/frrad/mooo/internal/privatejson"
	"github.com/frrad/mooo/internal/protocol/chatmeta"
	"github.com/frrad/mooo/internal/protocol/events"

	"os"
	"os/signal"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

type event map[string]any

var write sync.Mutex

func emit(e event) {
	write.Lock()
	defer write.Unlock()
	if json.NewEncoder(os.Stdout).Encode(e) != nil {
		os.Exit(1)
	}
}

type command struct {
	Unavailable map[string]string

	Kind, Request, To, Body  string
	After                    map[string]string
	Anchor, Sender, Original string
	MessageType              int32
	Remove                   bool
}
type line struct {
	ID, Body, Sender, Reply string
	Time                    int64
	Mine, Delete, Edited    bool
	MessageType             int32
}

func message(e events.Event, me int64) (line, bool) {
	var l line
	var id, sender int64
	switch m := e.(type) {
	case events.TextMessage:
		id, sender, l.Time, l.Body, l.Edited = m.LogID, m.AuthorID, m.SentAt, m.Message, m.Revision > 0
	case events.ReplyMessage:
		l.MessageType = 26
		id, sender, l.Time, l.Body, l.Reply = m.LogID, m.AuthorID, m.SentAt, m.Message, fmt.Sprint(m.Source.LogID)
	case events.StickerMessage:
		id, sender, l.Time, l.Body, l.MessageType = m.LogID, m.AuthorID, m.SentAt, m.Message, m.Type
		if l.Body == "" {
			l.Body = "Sticker"
		}
	case events.FileMessage:
		id, sender, l.Time, l.Body, l.MessageType = m.Message.LogID, m.Message.AuthorID, m.Message.SentAt, "File", 18
	case events.VideoMessage:
		id, sender, l.Time, l.Body, l.MessageType = m.Message.LogID, m.Message.AuthorID, m.Message.SentAt, "Video", 3
	case events.AudioMessage:
		id, sender, l.Time, l.Body, l.MessageType = m.Message.LogID, m.Message.AuthorID, m.Message.SentAt, "Audio", 5
	case events.MultiPhotoMessage:
		id, sender, l.Time, l.Body, l.MessageType = m.Message.LogID, m.Message.AuthorID, m.Message.SentAt, "Photos", 27
	case events.PhotoMessage:
		l.MessageType = 2
		id, sender, l.Time, l.Body = m.Message.LogID, m.Message.AuthorID, m.Message.SentAt, "Photo"
	case events.MessageEdited:
		v, ok := message(m.Modified, me)
		v.ID = fmt.Sprint(m.TargetLogID)
		v.Edited = true
		return v, ok
	case events.MessageDeleted:
		return line{ID: fmt.Sprint(m.TargetLogID), Delete: true}, true
	case events.DeletedMessage:
		return line{ID: fmt.Sprint(m.LogID), Delete: true}, true
	default:
		return l, false
	}
	l.ID = fmt.Sprint(id)
	l.Sender = fmt.Sprint(sender)
	l.Mine = sender == me
	return l, id > 0 && l.Time > 0
}
func allowed(c chatmeta.ChatData) bool {
	return c.LinkID == 0 && (c.Meta == nil || !c.Meta.ChatHide) && (c.Type == "DirectChat" || c.Type == "MultiChat")
}
func row(c chatmeta.ChatData, me int64) event {
	name := strings.Join(c.DisplayNicknames, ", ")
	if c.Meta != nil && c.Meta.Name != "" {
		name = c.Meta.Name
	}
	members := map[string]string{}
	peer := ""
	for i, uid := range c.DisplayUserIDs {
		if uid == me {
			continue
		}
		if i < len(c.DisplayNicknames) {
			members[fmt.Sprint(uid)] = c.DisplayNicknames[i]
		}
		if c.Type == "DirectChat" {
			peer = fmt.Sprint(uid)
		}
	}
	return event{"ID": fmt.Sprint(c.ChatID), "Group": c.Type == "MultiChat", "Title": name, "Members": members, "Peer": peer}
}

// Raise only a queued, authorized conversation. Never issue another
// request for an exhausted room just because the user scrolls.
func promote(q []int64, id int64) {
	if i := slices.Index(q, id); i > 0 {
		copy(q[1:i+1], q[:i])
		q[0] = id
	}
}

func run(ctx context.Context, path, mode string, commands <-chan command) error {
	if mode == "pair" {
		if err := enroll(ctx, path); err != nil {
			return err
		}
	}
	store, err := authstate.Open(path)
	if err != nil {
		return err
	}
	state, err := store.Snapshot()
	if err != nil || state.Credentials == nil {
		return invalid
	}
	me := state.Credentials.UserID
	emit(event{"kind": "identity", "account": fmt.Sprint(me)})
	var init command
	select {
	case <-ctx.Done():
		return ctx.Err()
	case init = <-commands:
	}
	if init.Kind != "resume" {
		return invalid
	}
	cli, err := client.OpenWithOptions(path, nil, client.OpenOptions{FullChatList: true})
	if err != nil {
		return err
	}
	defer cli.Shutdown(context.Background())
	connectCtx, cancelConnect := context.WithTimeout(ctx, 60*time.Second)
	defer cancelConnect()
	if err := cli.Connect(connectCtx); err != nil {
		return err
	}
	stream, err := cli.Events(ctx)
	if err != nil {
		return err
	}
	chats, err := cli.ListChats(ctx)
	if err != nil {
		return err
	}
	rooms := map[int64]chatmeta.ChatData{}
	cursors := map[int64]int64{}
	var queue, photos []int64
	for _, c := range chats {
		if !allowed(c) {
			continue
		}
		rooms[c.ChatID] = c
		r := row(c, me)
		if last, err := events.DecodeChatLog(c.ChatID, c.LastChatLog); err == nil {
			if m, ok := message(last, me); ok {
				r["Messages"] = []line{m}
			}
		}
		emit(event{"kind": "chat", "chat": r})
		cur, _ := strconv.ParseInt(init.After[fmt.Sprint(c.ChatID)], 10, 64)
		cursors[c.ChatID] = cur
		if (ceiling(c) > cur || cur == 0) && init.Unavailable[fmt.Sprint(c.ChatID)] != fmt.Sprint(ceiling(c)) {
			queue = append(queue, c.ChatID)
		}
		if group, _ := chatmeta.ProjectGroupDisplay(c); c.Type == "DirectChat" || group.ImageURL != "" {
			photos = append(photos, c.ChatID)
		}
	}
	inventory := make([]string, 0, len(rooms))
	for id := range rooms {
		inventory = append(inventory, fmt.Sprint(id))
	}
	emit(event{"kind": "online", "inventory": inventory})
	timer := time.NewTicker(1050 * time.Millisecond)
	defer timer.Stop()
	type historyResult struct {
		id   int64
		page client.HistoryPage
		err  error
	}
	history := make(chan historyResult, 1)
	loading := false
	photoBusy := make(chan struct{}, 1)
	// Newer chat heads are more likely to be inside the service history window.
	slices.SortStableFunc(queue, func(a, b int64) int { return cmp.Compare(ceiling(rooms[b]), ceiling(rooms[a])) })

	failures := map[int64]int{}
	retryAt := map[int64]time.Time{}
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case cmd := <-commands:
			if cmd.Kind != "history" && cmd.Kind != "send" && cmd.Kind != "react" && cmd.Kind != "reply" {
				continue
			}
			id, _ := strconv.ParseInt(cmd.To, 10, 64)
			c, ok := rooms[id]
			if cmd.Kind == "history" {
				if ok {
					promote(queue, id)
				}
				continue
			}
			if !ok || cmd.Request == "" || (cmd.Kind != "react" && (strings.TrimSpace(cmd.Body) == "" || len([]rune(cmd.Body)) > 4096)) {
				emit(event{"kind": "rejected", "request": cmd.Request})
				continue
			}
			call, cancel := context.WithTimeout(ctx, 30*time.Second)
			action(call, cli, c, cmd, me)
			cancel()
		case update, ok := <-stream:
			if !ok {
				return invalid
			}
			if update.Err != nil {
				continue
			}
			switch m := update.Event.(type) {
			case events.Kickout:
				emit(event{"kind": "unlinked"})
				return nil
			case events.ChatLeft:
				delete(rooms, m.ChatID)
				emit(event{"kind": "chat", "chat": event{"ID": fmt.Sprint(m.ChatID), "Clear": true}})
				continue
			}
			id, _, has := events.MessagePosition(update.Event)
			if !has {
				continue
			}
			c, ok := rooms[id]
			if !ok {
				info, e := cli.ChatInfo(ctx, id)
				if e != nil || !allowed(info.ChatData) {
					continue
				}
				c = info.ChatData
				rooms[id] = c
			}
			if m, ok := message(update.Event, me); ok {
				r := row(c, me)
				r["Messages"] = []line{m}
				emit(event{"kind": "chat", "chat": r})
			}
		case <-timer.C:
			if len(photos) > 0 && len(photoBusy) == 0 {
				id := photos[0]
				photos = photos[1:]
				if c, ok := rooms[id]; ok {
					photoBusy <- struct{}{}
					go func(c chatmeta.ChatData) {
						defer func() { <-photoBusy }()
						call, cancel := context.WithTimeout(ctx, 52*time.Second)
						defer cancel()
						avatar := portrait(call, cli, c, me)
						if avatar != "" {
							emit(event{"kind": "portrait", "request": fmt.Sprint(c.ChatID), "avatar": avatar})
						} else {
							emit(event{"kind": "progress", "state": "noPhoto"})
						}
					}(c)
				}
			}
			// MEMBER and SYNCMSG share the same admission queue. Resolve the small
			// photo set before a server history floor starts its long cooldown.
			if loading || len(photos) > 0 || len(photoBusy) > 0 {
				continue
			}
			if len(queue) == 0 {
				continue
			}
			id := queue[0]
			queue = queue[1:]
			if time.Now().Before(retryAt[id]) {
				queue = append(queue, id)
				continue
			}
			c, ok := rooms[id]
			if !ok {
				continue
			}
			call, cancel := context.WithTimeout(ctx, 15*time.Second)
			if ceiling(c) <= cursors[id] {
				if info, err := cli.ChatInfo(call, id); err == nil && info.ChatData.ChatID == id && allowed(info.ChatData) {
					c = info.ChatData
					rooms[id] = c
				} else {
					cancel()
					emit(event{"kind": "progress", "state": "noInfo"})
					continue
				}
			}
			high := ceiling(c)
			if high <= cursors[id] {
				cancel()
				emit(event{"kind": "progress", "state": "noCursor"})
				continue
			}
			cancel()
			loading = true
			go func(id, cur, high int64) {
				call, cancel := context.WithTimeout(ctx, 55*time.Second)
				defer cancel()
				page, err := cli.ReadHistoryPage(call, id, cur, high, 300)
				history <- historyResult{id, page, err}
			}(id, cursors[id], high)
		case res := <-history:
			loading = false
			id, page, e := res.id, res.page, res.err
			c, ok := rooms[id]
			if !ok {
				continue
			}
			if e != nil || page.Next <= cursors[id] {
				reason := "pageError"
				if errors.Is(e, client.ErrHistoryBelowFloor) {
					reason = "expiredHistory"
				} else if errors.Is(e, client.ErrGapUnresolved) {
					reason = "historyGap"
				} else if errors.Is(e, client.ErrProtocol) {
					reason = "unsupportedHistory"
				}
				emit(event{"kind": "progress", "state": reason})
				if reason == "expiredHistory" {
					emit(event{"kind": "chat", "chat": event{"ID": fmt.Sprint(id), "HistoryState": "expired", "Unavailable": fmt.Sprint(ceiling(c))}})
				}
				if !errors.Is(e, client.ErrGapUnresolved) && failures[id] < 3 {
					failures[id]++
					retryAt[id] = time.Now().Add(time.Second * (5 << failures[id]))
					queue = append(queue, id)
				}
				continue
			}
			delete(failures, id)
			delete(retryAt, id)
			r := row(c, me)
			var items []line
			for _, evt := range page.Events {
				if m, ok := message(evt, me); ok {
					items = append(items, m)
				}
			}
			r["Messages"] = items
			r["After"] = fmt.Sprint(page.Next)
			r["HistoryState"] = "available"
			emit(event{"kind": "chat", "chat": r})
			cursors[id] = page.Next
			if !page.Complete {
				queue = append(queue, id)
			}
		}
	}
}
func main() {
	if len(os.Args) != 3 {
		return
	}
	syscall.Umask(0077)
	if os.Args[2] != "resume" && os.Args[2] != "pair" && os.Args[2] != "probe" {
		os.Exit(2)
	}
	if privatejson.BindKey(os.Stdin) != nil {
		os.Exit(2)
	}
	if os.Args[2] == "probe" {
		if store, err := authstate.Create(os.Args[1], authstate.Config{DeviceName: "Test Mac", AppVersion: "26.8.0", OSVersion: "15.0", DeviceModel: "Mac"}); err == nil {
			if _, err = store.Snapshot(); err == nil {
				emit(event{"kind": "ready"})
				return
			}
		}
		os.Exit(1)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	cmds := make(chan command, 8)
	go func() {
		defer stop()
		s := bufio.NewScanner(os.Stdin)
		s.Buffer(nil, 4<<20)
		for s.Scan() {
			var c command
			if json.Unmarshal(s.Bytes(), &c) != nil {
				return
			}
			select {
			case cmds <- c:
			case <-ctx.Done():
				return
			}
		}
	}()
	if err := run(ctx, os.Args[1], os.Args[2], cmds); err != nil && ctx.Err() == nil {
		if errors.Is(err, client.ErrSignedOut) {
			emit(event{"kind": "unlinked"})
			return
		}
		emit(event{"kind": "failed"})
	}
}
