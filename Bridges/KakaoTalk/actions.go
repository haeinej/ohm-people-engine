package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"fmt"
	"image"
	"image/jpeg"
	_ "image/png"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/frrad/mooo/internal/client"
	"github.com/frrad/mooo/internal/protocol/chat"
	"github.com/frrad/mooo/internal/protocol/chatmeta"
	"github.com/frrad/mooo/internal/protocol/events"
	"github.com/frrad/mooo/internal/protocol/media"
	"github.com/frrad/mooo/internal/protocol/reactions"
)

// Use the thumbnail already supplied for this room first. The library checks the
// CDN host, redirects, MIME type, dimensions and size before we decode the data.
func thumbnail(raw []byte) string {
	im, _, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		return ""
	}
	w, h := im.Bounds().Dx(), im.Bounds().Dy()
	scale := max(1, (max(w, h)+319)/320)
	out := image.NewRGBA(image.Rect(0, 0, max(1, w/scale), max(1, h/scale)))
	for y := 0; y < out.Rect.Dy(); y++ {
		for x := 0; x < out.Rect.Dx(); x++ {
			out.Set(x, y, im.At(im.Bounds().Min.X+x*scale, im.Bounds().Min.Y+y*scale))
		}
	}
	var buf bytes.Buffer
	if jpeg.Encode(&buf, out, &jpeg.Options{Quality: 86}) != nil || buf.Len() > 131072 {
		return ""
	}
	return base64.StdEncoding.EncodeToString(buf.Bytes())
}
func portrait(ctx context.Context, cli *client.Client, c chatmeta.ChatData, me int64) string {
	httpClient := &http.Client{Timeout: 6 * time.Second}
	var raw string
	var peer int64
	if group, err := chatmeta.ProjectGroupDisplay(c); err == nil {
		raw = group.ImageURL
	}
	if c.Type == "DirectChat" {
		for i, uid := range c.DisplayUserIDs {
			if uid > 0 && uid != me {
				peer = uid
				if i < len(c.DisplayImageURLs) {
					raw = c.DisplayImageURLs[i]
				}
				break
			}
		}
	}
	if raw != "" {
		if strings.HasPrefix(raw, "http://") {
			raw = "https://" + strings.TrimPrefix(raw, "http://")
		}
		if data, err := media.DownloadAvatar(ctx, httpClient, raw); err == nil {
			return thumbnail(data)
		}
	}
	if peer > 0 {
		members, err := cli.Members(ctx, c.ChatID, []int64{peer})
		if err != nil || len(members) != 1 || members[0].UserID != peer {
			emit(event{"kind": "progress", "state": "noMember"})
			return ""
		}
		user := members[0]
		for _, url := range []string{user.ProfileImageURL, user.FullProfileImageURL, user.OriginalProfileImageURL} {
			if url == "" {
				continue
			}
			if strings.HasPrefix(url, "http://") {
				url = "https://" + strings.TrimPrefix(url, "http://")
			}
			if media.ValidateAvatarURL(url) != nil {
				emit(event{"kind": "progress", "state": "unknownCDN"})
				continue
			}
			if data, err := media.DownloadAvatar(ctx, httpClient, url); err == nil {
				return thumbnail(data)
			}
			emit(event{"kind": "progress", "state": "downloadFailed"})
		}
	}
	return ""
}

func ceiling(c chatmeta.ChatData) int64 {
	high := max(c.LastSeenLogID, c.LastServerLogID)
	if last, err := events.DecodeChatLog(c.ChatID, c.LastChatLog); err == nil {
		if id, n, ok := events.MessagePosition(last); ok && id == c.ChatID {
			high = max(high, n)
		}
	}
	return high
}
func action(ctx context.Context, cli *client.Client, c chatmeta.ChatData, cmd command, me int64) {
	status := "rejected"
	defer func() { emit(event{"kind": status, "request": cmd.Request}) }()
	var result chat.WriteResponse
	var err error
	id := c.ChatID
	if cmd.Kind == "send" {
		status = "uncertain"
		result, err = cli.SendText(ctx, id, cmd.Body)
	} else {
		logID, e := strconv.ParseInt(cmd.Anchor, 10, 64)
		if e != nil || logID <= 0 {
			return
		}
		if cmd.Kind == "react" {
			kind := reactions.Heart
			if cmd.Remove {
				kind = reactions.Cancel
			}
			status = "uncertain"
			if _, e := cli.React(ctx, reactions.Request{ChatID: id, LogID: logID, Type: kind, RequestID: time.Now().UnixMilli()}); e == nil {
				status = "sent"
			}
			return
		}
		if cmd.Kind != "reply" {
			return
		}
		sender, e := strconv.ParseInt(cmd.Sender, 10, 64)
		if e != nil || sender <= 0 {
			return
		}
		msgType := cmd.MessageType
		if msgType == 0 {
			msgType = 1
		}
		status = "uncertain"
		result, err = cli.SendReply(ctx, chat.ReplyRequest{ChatID: id, Message: cmd.Body, Target: chat.ReplyTarget{LogID: logID, UserID: sender, Type: msgType, Message: cmd.Original}})
	}
	if err != nil || result.LogID <= 0 || result.ChatID != id {
		return
	}
	r := row(c, me)
	r["Messages"] = []line{{ID: fmt.Sprint(result.LogID), Time: result.SendAt, Body: cmd.Body, Mine: true, Sender: fmt.Sprint(me), Reply: cmd.Anchor}}
	emit(event{"kind": "chat", "chat": r})
	status = "sent"
}
