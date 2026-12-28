package main

import (
	"bytes"
	"context"
	"maunium.net/go/mautrix"
	b "maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestConnectorLogin(t *testing.T) {
	for service := range factories {
		t.Run(service, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			db, err := openStore("", nil)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			l := &local{db: db.RawDB, emit: func(update) {}}
			br, err := boot(ctx, service, db, l)
			if err != nil {
				t.Fatal(err)
			}
			defer br.StopWithTimeout(time.Second)
			user, err := br.GetUserByMXID(ctx, owner)
			if err != nil {
				t.Fatal(err)
			}
			login, err := br.Network.CreateLogin(ctx, user, flows[service])
			if err != nil {
				t.Fatal(err)
			}
			if service == "signal" || service == "line" || service == "gmessages" {
				if _, ok := login.(b.LoginProcessDisplayAndWait); !ok {
					t.Fatal("expected pairing")
				}
				return
			}
			first, err := login.Start(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer login.Cancel()
			if service == "twitter" {
				if _, ok := login.(b.LoginProcessCookies); !ok || first.Type != b.LoginStepTypeCookies || first.CookiesParams == nil || first.CookiesParams.URL != "https://x.com/i/flow/login" {
					t.Fatal("expected an X web sign-in")
				}
				return
			}
			if first.Type != b.LoginStepTypeUserInput || first.UserInputParams == nil || len(first.UserInputParams.Fields) == 0 {
				t.Fatalf("unexpected %v", first.Type)
			}
			for _, f := range first.UserInputParams.Fields {
				if f.ID == "" {
					t.Fatal("empty field")
				}
				t.Logf("%s %s", f.ID, f.Type)
			}
		})
	}
}
func TestInbox(t *testing.T) {
	ctx := context.Background()
	file := filepath.Join(t.TempDir(), "cache.db")
	key := bytes.Repeat([]byte{10}, 32)
	db, err := openStore(file, key)
	if err != nil {
		t.Fatal(err)
	}
	var stream []update
	l := &local{db: db.RawDB, emit: func(u update) { stream = append(stream, u) }}
	if err = l.Start(ctx); err != nil {
		t.Fatal(err)
	}
	a := actor{l, "@peer:ohm.local"}
	room, err := a.CreateRoom(ctx, &mautrix.ReqCreateRoom{Name: "fixture", IsDirect: true})
	if err != nil {
		t.Fatal(err)
	}
	if err = a.SetDisplayName(ctx, "A"); err != nil {
		t.Fatal(err)
	}
	msg := &event.MessageEventContent{MsgType: event.MsgText, Body: "synthetic-secret", BeeperDisappearingTimer: &event.BeeperDisappearingTimer{}}
	extra := &b.MatrixSendExtra{MessageMeta: &database.Message{ID: "one"}}
	incoming := func() id.EventID {
		resp, e := a.SendMessage(ctx, room, event.EventMessage, &event.Content{Parsed: msg}, extra)
		if e != nil {
			t.Fatal(e)
		}
		return resp.EventID
	}
	first := incoming()
	if first != incoming() || len(stream) != 2 || stream[0].Chat.Messages[0].Name != "A" {
		t.Fatal("room mapping")
	}
	msg.BeeperDisappearingTimer.Timer.Duration = time.Second
	incoming()
	if len(stream) != 2 {
		t.Fatal("expiring message retained")
	}
	l.send(ctx, nil, command{Kind: "reply", Request: "mismatch", To: string(room), Anchor: "stale", Body: "bad"})
	if stream[2].Kind != "rejected" {
		t.Fatal("unsafe reply")
	}
	l.pending.Store(id.EventID("$out_a"), command{Request: "a", Kind: "send", Body: "sent test"})
	l.SendMessageStatus(ctx, &b.MessageStatus{Status: event.MessageStatusSuccess}, &b.MessageStatusEventInfo{SourceEventID: "$out_a", RoomID: room})
	if stream[len(stream)-1].Kind != "sent" {
		t.Fatal("ack")
	}
	db.Close()
	raw, e := os.ReadFile(file)
	if e != nil || strings.Contains(string(raw), "synthetic-secret") {
		t.Fatal("unprotected")
	}
	wrong, e := openStore(file, make([]byte, 32))
	if e == nil {
		wrong.Close()
		t.Fatal("wrong key accepted")
	}
	db, e = openStore(file, key)
	if e != nil {
		t.Fatal(e)
	}
	defer db.Close()
	l.db = db.RawDB
	stream = nil
	if e = l.replay(ctx); e != nil || len(stream) != 1 || len(stream[0].Chat.Messages) != 2 {
		t.Fatal("replay", e)
	}
	_, err = a.SendMessage(ctx, room, event.EventRedaction, &event.Content{Parsed: &event.RedactionEventContent{Redacts: first}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	stream = nil
	if e = l.replay(ctx); e != nil || !stream[0].Chat.Messages[0].Delete {
		t.Fatal("redaction", e)
	}
}

func TestAuthenticationBranches(t *testing.T) {
	for _, tc := range []struct{ provider, step, url, reason string }{
		{"meta", "fi.mau.meta.cookies", "https://www.facebook.com/", ""},
		{"meta", "fi.mau.meta.inbox_cookies", "https://www.messenger.com/?no_redirect=true", ""},
		{"meta", "fi.mau.meta.cookies", "https://www.facebook.com.example.org/", "unsupported"},
		{"reddit", "fi.mau.reddit.captcha_otp", "", "challenge"},
		{"slack", "fi.mau.slack.login.email_captcha", "", "challenge"},
		{"slack", "fi.mau.slack.login.workspace_browser", "", "workspace"},
	} {
		kind, _, _, err := webStep(tc.provider, tc.step, tc.url)
		if tc.reason == "" {
			if err != nil || kind != "metaWeb" {
				t.Fatal("missing provider page")
			}
		} else if err == nil || loginReason(err) != tc.reason {
			t.Fatal("wrong challenge classification")
		}
	}
	if _, e := pairingFlow("slack", "facebook"); e == nil {
		t.Fatal("allowed wrong provider")
	}
}
