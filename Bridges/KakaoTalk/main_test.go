package main

import (
	"github.com/frrad/mooo/internal/authstate"
	"github.com/frrad/mooo/internal/protocol/chatmeta"
	"github.com/frrad/mooo/internal/protocol/events"
	"github.com/frrad/mooo/internal/protocol/registration"
	"slices"
	"testing"
)

func TestPrivacyAndRouting(t *testing.T) {
	for _, c := range []chatmeta.ChatData{{Type: "SecretChat"}, {Type: "MultiChat", LinkID: 5}, {Type: "DirectChat", Meta: &chatmeta.RoomMeta{ChatHide: true}}} {
		if allowed(c) {
			t.Fatal("hidden room")
		}
	}
	c := chatmeta.ChatData{ChatID: 2, Type: "DirectChat", DisplayUserIDs: []int64{4}, DisplayNicknames: []string{"Test"}}
	if !allowed(c) || row(c, 1)["Peer"] != "4" {
		t.Fatal("direct room")
	}
	m, ok := message(events.TextMessage{ChatID: 2, LogID: 7, SentAt: 100, AuthorID: 1, Message: "Hello"}, 1)
	if !ok || !m.Mine || m.ID != "7" || m.Body != "Hello" {
		t.Fatal("mapping")
	}
	d, ok := message(events.MessageDeleted{TargetLogID: 7}, 1)
	if !ok || !d.Delete || d.ID != "7" {
		t.Fatal("deletion")
	}
}
func TestQRDomain(t *testing.T) {
	v := validator{}
	for _, p := range []string{"https://katalk.kakao.com/talk/account/qrCodeLogin/info.json?id=sample", "/talk/account/qrCodeLogin/info.json?id=sample"} {
		if v.Validate(registration.QRPresentation{ID: "sample", Payload: p}) != nil {
			t.Fatal("valid challenge")
		}
	}
	for _, p := range []string{"https://example.com/talk/account/qrCodeLogin/info.json?id=sample", "/talk/account/qrCodeLogin/info.json?id=other", "/talk/account/qrCodeLogin/info.json?id=sample&other=1"} {
		if v.Validate(registration.QRPresentation{ID: "sample", Payload: p}) == nil {
			t.Fatal("unexpected challenge")
		}
	}
}

func TestRejoinAndHistory(t *testing.T) {
	prev := &authstate.Credentials{UserID: 7}
	if sameOwner(prev, 8) || !sameOwner(prev, 7) || !sameOwner(nil, 7) {
		t.Fatal("reconnect must retain owner")
	}
	q := []int64{11, 12, 13}
	promote(q, 13)
	promote(q, 90)
	promote(q, 13)
	if !slices.Equal(q, []int64{13, 11, 12}) {
		t.Fatal("invalid queue")
	}
}
