package main

import (
	"context"
	"encoding/base64"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
	"io"
	"net/http"
	"strings"
	"time"
)

// Only existing, unlocked chats can request a photo or earlier history.
// A history request is addressed to this account's own linked phone.
func (c *cache) fetch(ctx context.Context, client *whatsmeow.Client, cmd command) {
	jid, err := types.ParseJID(cmd.To)
	if err != nil || chat(jid) == nil {
		return
	}
	if _, ok := c.target(cmd.To); !ok {
		return
	}
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	if cmd.Kind == "history" {
		if cmd.Anchor == "" || cmd.Time <= 0 {
			return
		}
		anchor := types.MessageInfo{MessageSource: types.MessageSource{Chat: jid, IsFromMe: cmd.Mine}, ID: cmd.Anchor, Timestamp: time.Unix(cmd.Time, 0)}
		_, _ = client.SendPeerMessage(ctx, client.BuildHistorySyncRequest(&anchor, 50))
		return
	}
	info, err := client.GetProfilePictureInfo(ctx, jid, &whatsmeow.GetProfilePictureParams{Preview: true})
	if err != nil || info == nil {
		return
	}
	req, err := http.NewRequestWithContext(ctx, "GET", info.URL, nil)
	if err != nil || req.URL.Scheme != "https" || req.URL.User != nil || !strings.HasSuffix(req.URL.Hostname(), ".whatsapp.net") {
		return
	}
	h := http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := h.Do(req)
	if err != nil {
		return
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 131073))
	if err == nil && resp.StatusCode == 200 && len(raw) <= 131072 && http.DetectContentType(raw) == "image/jpeg" {
		c.emit(update{Kind: "portrait", Request: cmd.To, Avatar: base64.StdEncoding.EncodeToString(raw)})
	}
}
