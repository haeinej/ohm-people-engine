package main

import (
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const testHost = "s.whatsapp.net"
const testGroupHost = "g.us"

func TestInbox(t *testing.T) {
	me := types.NewJID("100", types.DefaultUserServer)
	other := types.NewJID("200", types.DefaultUserServer)
	cli := &whatsmeow.Client{Store: &store.Device{ID: &me}}
	var got []update
	r := reader{cli, func(u update) { got = append(got, u) }}
	fixture := func(id, body string, mine bool, ts uint64) *waHistorySync.HistorySyncMsg {
		return &waHistorySync.HistorySyncMsg{Message: &waWeb.WebMessageInfo{
			Key:     &waCommon.MessageKey{ID: proto.String(id), FromMe: proto.Bool(mine)},
			Message: &waE2E.Message{Conversation: proto.String(body)}, MessageTimestamp: proto.Uint64(ts),
		}}
	}
	r.handle(&events.HistorySync{Data: &waHistorySync.HistorySync{
		Conversations: []*waHistorySync.Conversation{
			{ID: proto.String(other.String()), LidJID: proto.String("222@lid"), Name: proto.String("Mina"), Messages: []*waHistorySync.HistorySyncMsg{
				fixture("b", "See you at five", true, 2000), fixture("a", "안녕 👋", false, 1000),
			}},
			{ID: proto.String("333@" + testHost), Locked: proto.Bool(true), Messages: []*waHistorySync.HistorySyncMsg{fixture("private", "do not show", false, 1000)}},
			{ID: proto.String("1-2@" + testGroupHost), Name: proto.String("Studio"), LastMsgTimestamp: proto.Uint64(1234)},
		},
	}})
	if len(got) != 5 || got[0].Directory.Aliases["222@lid"] != other.String() || len(got[1].Chat.Messages) != 2 || !got[1].Chat.Messages[0].Mine || got[1].Chat.Messages[1].Body != "안녕 👋" || len(got[2].Chat.Messages) > 0 || !got[3].Chat.Group {
		t.Fatal("history conversion failed")
	}
	ev := &events.Message{Info: types.MessageInfo{MessageSource: types.MessageSource{Chat: other, Sender: other}, ID: "c", Timestamp: time.Unix(3000, 0)}, Message: &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: proto.String("New message")}}}
	r.handle(ev)
	r.handle(ev)
	r.handle(&events.DeleteForMe{ChatJID: other, MessageID: "a"})
	if len(got) != 8 || got[5].Chat.Messages[0].Body != "New message" || !got[7].Chat.Messages[0].Delete {
		t.Fatal("live event or removal missing")
	}
	ev.IsViewOnce = true
	if l, ok := readLine(ev); !ok || l.Body != "View once" {
		t.Fatal("view once leak")
	}
	ev.IsViewOnce = false
	ev.IsEphemeral = true
	if l, ok := readLine(ev); !ok || l.Body != "Disappearing message" {
		t.Fatal("temporary message leak")
	}
}
