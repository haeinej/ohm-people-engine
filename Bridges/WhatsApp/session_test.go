package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	wa "go.mau.fi/mautrix-whatsapp/pkg/connector"
	"go.mau.fi/mautrix-whatsapp/pkg/waid"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waAdv"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"maunium.net/go/mautrix/bridgev2/database"
)

type fakeTransport struct {
	to      types.JID
	body    string
	fail    bool
	calls   int
	timer   uint32
	checked bool
}

func (*fakeTransport) IsConnected() bool { return true }
func (*fakeTransport) IsLoggedIn() bool  { return true }
func (f *fakeTransport) SendMessage(_ context.Context, to types.JID, m *waE2E.Message, opts ...whatsmeow.SendRequestExtra) (whatsmeow.SendResponse, error) {
	f.calls++
	f.to = to
	f.checked = len(opts) == 1 && opts[0].CheckPermissions
	f.body = m.GetConversation()
	if ext := m.GetExtendedTextMessage(); ext != nil {
		f.body = ext.GetText()
		f.timer = ext.GetContextInfo().GetExpiration()
	}
	if f.fail {
		return whatsmeow.SendResponse{}, errors.New("no ack")
	}
	return whatsmeow.SendResponse{ID: "ack", Timestamp: time.Unix(900, 0)}, nil
}

// A test companion is never connected to a network. Load it through the same
// device store + bridge login tables a fresh helper process will use.
func TestReopenAndSend(t *testing.T) {
	ctx := t.Context()
	dir := filepath.Join(t.TempDir(), "session")
	f, err := lockStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if second, err := lockStore(dir); err == nil {
		second.Close()
		t.Fatal("overlapping helpers")
	}
	path := filepath.Join(dir, "test cache.db")
	secret := make([]byte, 32)
	rand.Read(secret)
	var updates []update
	emit := func(u update) { updates = append(updates, u) }
	const address = "555@" + testHost
	for pass := 0; pass < 2; pass++ {
		db, err := openStore(path, secret)
		if err != nil {
			t.Fatal(err)
		}
		box, err := newCache(db.RawDB, emit)
		if err != nil {
			t.Fatal(err)
		}
		br, err := boot(ctx, db, func(update) {}, box.record)
		if err != nil {
			t.Fatal(err)
		}
		user, err := br.GetUserByMXID(ctx, owner)
		if err != nil {
			t.Fatal(err)
		}
		if pass == 0 {
			net := br.Network.(*inboxConnector)
			device := net.DeviceStore.NewDevice()
			jid := types.NewADJID("100", 0, 4)
			device.ID = &jid
			device.Account = &waAdv.ADVSignedDeviceIdentity{Details: []byte("fixture only"), AccountSignature: make([]byte, 64), AccountSignatureKey: make([]byte, 32), DeviceSignature: make([]byte, 64)}
			if err = device.Save(ctx); err != nil {
				t.Fatal(err)
			}
			if _, err = user.NewLogin(ctx, &database.UserLogin{ID: waid.MakeUserLoginID(jid), Metadata: &waid.UserLoginMetadata{WADeviceID: jid.Device}}, nil); err != nil {
				t.Fatal(err)
			}
			box.record(update{Kind: "directory", Directory: &directory{Names: map[string]string{address: "local test name"}}})
			box.record(update{Kind: "chat", Chat: &chatDelta{ID: address, Messages: []line{{ID: "incoming", Time: 22, Body: "local message only"}}}})
			fake := new(fakeTransport)
			cmd := command{Kind: "send", To: address, Request: "one", Body: "안녕 👋"}
			box.send(ctx, fake, cmd)
			if fake.calls != 1 || fake.to.String() != address || fake.body != cmd.Body || updates[len(updates)-1].Kind != "sent" {
				t.Fatal("wrong target or acknowledgement")
			}
			cmd.To = "999@" + testHost
			box.send(ctx, fake, cmd)
			if fake.calls != 1 || updates[len(updates)-1].Kind != "rejected" {
				t.Fatal("unlisted target")
			}
			fake.fail = true
			cmd.To = address
			box.send(ctx, fake, cmd)
			if fake.calls != 2 || updates[len(updates)-1].Kind != "uncertain" {
				t.Fatal("automatic retry or false success")
			}
			for _, u := range updates {
				if u.Kind == "cache_error" {
					t.Fatal("cache write failed")
				}
			}
		} else {
			login := user.GetDefaultLogin()
			if login == nil || login.Client.(*wa.WhatsAppClient).Client == nil {
				t.Fatal("missing saved companion")
			}
			updates = nil
			if err = box.replay(ctx); err != nil {
				t.Fatal(err)
			}
			if len(updates) != 2 || updates[0].Directory.Names[address] != "local test name" || len(updates[1].Chat.Messages) != 2 {
				t.Fatal("missing cached messages")
			}
			box.record(update{Kind: "chat", Chat: &chatDelta{ID: address, Locked: true}})
			if _, ok := box.target(address); ok {
				t.Fatal("locked target")
			}
		}
		br.Stop()
		raw, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		for _, s := range []string{"SQLite format", "local message only", "local test name", "fixture only"} {
			if bytes.Contains(raw, []byte(s)) {
				t.Fatal("unexpected plaintext")
			}
		}
		if wrong, err := openStore(path, make([]byte, 32)); err == nil {
			wrong.Close()
			t.Fatal("wrong key accepted")
		}
	}
}

func TestSendAfterReplay(t *testing.T) {
	db, err := openStore("", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var events []update
	emit := func(u update) { events = append(events, u) }
	box, err := newCache(db.RawDB, emit)
	if err != nil {
		t.Fatal(err)
	}
	const lid, pn = "200@lid", "300@" + testHost
	dir := newDirectory()
	dir.pair(pn, lid)
	box.record(update{Kind: "directory", Directory: dir})
	ttl := uint32(86400)
	box.record(update{Kind: "chat", Chat: &chatDelta{ID: lid, Timer: &ttl}})
	restored, err := newCache(db.RawDB, emit)
	if err != nil {
		t.Fatal(err)
	}
	if err = restored.replay(t.Context()); err != nil {
		t.Fatal(err)
	}
	fake := new(fakeTransport)
	req := command{Kind: "send", Request: "1", To: pn, Body: "temporary text"}
	restored.send(t.Context(), fake, req)
	if fake.calls != 1 || !fake.checked || fake.timer != ttl || fake.body != req.Body || fake.to.String() != pn {
		t.Fatal("incorrect destination, permissions or disappearing timer")
	}
	var stored string
	if err = db.RawDB.QueryRow("SELECT value FROM ohm_chat WHERE id=?", pn).Scan(&stored); err != nil {
		t.Fatal(err)
	}
	if bytes.Contains([]byte(stored), []byte(req.Body)) || !bytes.Contains([]byte(stored), []byte("Disappearing message")) {
		t.Fatal("unexpected cached text")
	}
	restored.record(update{Kind: "chat", Chat: &chatDelta{ID: lid, Locked: true}})
	req.Request = "2"
	restored.send(t.Context(), fake, req)
	if fake.calls != 1 || events[len(events)-1].Kind != "rejected" {
		t.Fatal("locked alias accepted")
	}
}
