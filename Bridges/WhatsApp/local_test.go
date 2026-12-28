package main

import (
	"slices"
	"testing"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	n "maunium.net/go/mautrix/bridgev2/networkid"
)

// Exercise the pinned WhatsApp converter and bridgev2 delivery path offline.
// No socket, phone number, WhatsApp credentials, or live message needed.
func TestLocalText(t *testing.T) {
	ctx := t.Context()
	var got []update
	br, err := start(ctx, func(u update) { got = append(got, u) })
	if err != nil {
		t.Fatal(err)
	}
	defer br.Stop()
	net := br.Network.(*inboxConnector)
	if _, err = br.GetUserByMXID(ctx, owner); err != nil {
		t.Fatal(err)
	}
	if len(net.GetLoginFlows()) == 0 {
		t.Fatal("missing login flows")
	}
	portal, err := br.GetPortalByKey(ctx, n.PortalKey{ID: "test", Receiver: "preview"})
	if err != nil {
		t.Fatal(err)
	}
	portal.MXID = br.Matrix.GenerateDeterministicRoomID(portal.PortalKey)
	actor := br.Matrix.GhostIntent("alice")
	if id, ok := br.Matrix.ParseGhostMXID(actor.GetMXID()); !ok || id != "alice" {
		t.Fatal("identity mismatch")
	}
	text := "local test only"
	message := &waE2E.Message{Conversation: &text}
	client := whatsmeow.NewClient(net.DeviceStore.NewDevice(), nil)
	cvt := net.MsgConv.ToMatrix(ctx, portal, client, actor, message, message, &types.MessageInfo{}, false, false, nil)
	if len(cvt.Parts) != 1 || cvt.Parts[0].Content.Body != text {
		t.Fatal("conversion failed")
	}
	for _, m := range []n.MessageID{"first", "first", "second"} {
		parts, result := portal.Internal().SendConvertedMessage(ctx, nil, m, actor, "alice", cvt, time.Now(), 0, nil, false)
		if result.Error != nil || len(parts) != 1 {
			t.Fatalf("delivery failed: %v", result.Error)
		}
	}
	if !slices.Equal(got, []update{{Kind: "text"}, {Kind: "text"}}) {
		t.Fatalf("unexpected output: %v", got)
	}
	var file string
	if err = br.DB.RawDB.QueryRow("SELECT file FROM pragma_database_list WHERE name='main'").Scan(&file); err != nil || file != "" {
		t.Fatal("expected ephemeral database", err)
	}
}
