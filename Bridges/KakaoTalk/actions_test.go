package main

import (
	"bytes"
	"encoding/base64"
	"github.com/frrad/mooo/internal/protocol/chatmeta"
	"github.com/frrad/mooo/internal/protocol/events"
	"image"
	"image/jpeg"
	"image/png"
	"testing"
)

func TestPhotoAndHistory(t *testing.T) {
	var source bytes.Buffer
	if err := png.Encode(&source, image.NewRGBA(image.Rect(0, 0, 880, 880))); err != nil {
		t.Fatal(err)
	}
	raw, err := base64.StdEncoding.DecodeString(thumbnail(source.Bytes()))
	if err != nil || len(raw) > 131072 {
		t.Fatal("not a bounded JPEG")
	}
	conf, err := jpeg.DecodeConfig(bytes.NewReader(raw))
	if err != nil || conf.Width > 320 || conf.Width != conf.Height {
		t.Fatal("invalid thumbnail")
	}
	if thumbnail([]byte("garbage")) != "" {
		t.Fatal("invalid image")
	}
	for _, c := range []chatmeta.ChatData{{LastSeenLogID: 11}, {LastSeenLogID: 5, LastServerLogID: 11}} {
		if ceiling(c) != 11 {
			t.Fatal("missed history cursor")
		}
	}
	item, ok := message(events.ReplyMessage{LogID: 125, AuthorID: 34, SentAt: 10, Source: events.ReplySource{LogID: 123}}, 77)
	if !ok || item.Reply != "123" || item.MessageType != 26 || item.Mine {
		t.Fatal("wrong reply metadata")
	}
}
