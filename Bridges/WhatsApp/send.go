package main

import (
	"context"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
)

type command struct {
	Original, Sender string
	Remove           bool
	Anchor           string `json:"anchor"`
	Time             int64  `json:"time"`
	Mine             bool   `json:"mine"`
	Kind             string `json:"kind"`
	Request          string `json:"request"`
	To               string `json:"to"`
	Body             string `json:"body"`
}

type sender interface {
	IsLoggedIn() bool
	IsConnected() bool
	SendMessage(context.Context, types.JID, *waE2E.Message, ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error)
}

func (c *cache) send(ctx context.Context, client sender, req command) {
	result := update{Request: req.Request, Kind: "rejected"}
	defer func() { c.emit(result) }()
	switch req.Kind {
	case "send", "reply":
		if strings.TrimSpace(req.Body) == "" {
			return
		}
	case "pin", "unpin", "pinChat", "unpinChat", "archiveChat", "restoreChat", "react":
	default:
		return
	}
	if req.Request == "" || len(req.Body) > 32768 ||
		client == nil || !client.IsLoggedIn() || !client.IsConnected() {
		return
	}
	to, err := types.ParseJID(req.To)
	if err != nil || to.ToNonAD().String() != req.To || chat(to) == nil {
		return
	}
	timer, ok := c.target(req.To)
	if !ok {
		return
	}
	msg := &waE2E.Message{Conversation: &req.Body}
	if timer > 0 {
		msg = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: &req.Body, ContextInfo: &waE2E.ContextInfo{Expiration: &timer}}}
	}
	if req.Kind != "send" {
		real, ok := client.(*whatsmeow.Client)
		if !ok || req.Anchor == "" {
			return
		}
		author, err := types.ParseJID(req.Sender)
		if req.Mine && real.Store.ID != nil {
			author = real.Store.ID.ToNonAD()
			err = nil
		}
		if err != nil || author.IsEmpty() {
			return
		}
		if req.Kind == "pinChat" || req.Kind == "unpinChat" || req.Kind == "archiveChat" || req.Kind == "restoreChat" {
			patch := appstate.BuildPin(to, req.Kind == "pinChat")
			if req.Kind == "archiveChat" || req.Kind == "restoreChat" {
				if req.Time <= 0 {
					return
				}
				patch = appstate.BuildArchive(to, req.Kind == "archiveChat", time.UnixMilli(req.Time), real.BuildMessageKey(to, author, req.Anchor))
			}
			call, cancel := context.WithTimeout(ctx, 35*time.Second)
			defer cancel()
			result.Kind = "uncertain"
			if real.SendAppState(call, patch) == nil {
				result.Kind = "sent"
			}
			return
		}
		if req.Kind == "pin" || req.Kind == "unpin" {
			which := waE2E.PinInChatMessage_PIN_FOR_ALL
			if req.Kind == "unpin" {
				which = waE2E.PinInChatMessage_UNPIN_FOR_ALL
			}
			now := time.Now().UnixMilli()
			msg = &waE2E.Message{PinInChatMessage: &waE2E.PinInChatMessage{Key: real.BuildMessageKey(to, author, req.Anchor), Type: &which, SenderTimestampMS: &now}}
			if req.Kind == "pin" {
				duration := uint32(7 * 86400)
				msg.MessageContextInfo = &waE2E.MessageContextInfo{MessageAddOnDurationInSecs: &duration}
			}
		} else if req.Kind == "react" {
			emoji := "❤️"
			if req.Remove {
				emoji = ""
			}
			msg = real.BuildReaction(to, author, req.Anchor, emoji)
		} else {
			participant := author.ToNonAD().String()
			ci := &waE2E.ContextInfo{StanzaID: &req.Anchor, Participant: &participant, QuotedMessage: &waE2E.Message{Conversation: &req.Original}}
			if timer > 0 {
				ci.Expiration = &timer
			}
			msg = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: &req.Body, ContextInfo: ci}}
		}
	}
	sendCtx, cancel := context.WithTimeout(ctx, 40*time.Second)
	defer cancel()
	// A network timeout may occur after delivery. Never retry automatically.
	resp, err := client.SendMessage(sendCtx, to, msg, whatsmeow.SendRequestExtra{CheckPermissions: true, Timeout: 30 * time.Second})
	if err != nil || resp.ID == "" || resp.Timestamp.IsZero() {
		result.Kind = "uncertain"
		return
	}
	if req.Kind != "send" && req.Kind != "reply" {
		result.Kind = "sent"
		return
	}
	item := line{Reply: req.Anchor, ID: resp.ID, Time: resp.Timestamp.Unix(), Body: req.Body, Mine: true}
	if timer > 0 {
		item.Body = "Disappearing message"
	}
	row := chat(to)
	row.Messages = []line{item}
	c.record(update{Kind: "chat", Chat: row})
	result.Kind = "sent"
}
