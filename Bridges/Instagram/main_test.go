package main

import (
	"encoding/json"
	"strings"
	"testing"

	s "go.mau.fi/mautrix-meta/pkg/instameow/slidetypes"
)

func TestSummaryOnly(t *testing.T) {
	const fixture = `{"edges":[
   {"node":{"id":"first","timestamp_ms":"1746061200000","content":{"__typename":"SlideMessageXMAContent","xma":{"target_url":"https://www.instagram.com/reel/secret/","caption_body_text":"secret","preview_image":{"url":"secret"}}}}},
   {"node":{"id":"second","timestamp_ms":"1747061200000","content":{"__typename":"SlideMessageText","text_body":"secret"}}},
   {"node":{"id":"third","content":{"__typename":"SlideMessageXMAContent","xma":{"target_url":"https://fakeinstagram.com/reel/secret/"}}}},
   {"node":{"id":"fourth","content":{"__typename":"SlideMessageRavenVideoContent"}}},
   {"node":null}
 ]}`
	var page s.SlideMessages
	if err := json.Unmarshal([]byte(fixture), &page); err != nil {
		t.Fatal(err)
	}
	row := thread{seen: map[string]bool{}}
	row.add(&page)
	row.add(&page)
	if row.Count != 4 || row.Text != 1 || row.Media != 0 || row.Reels != 1 || row.OtherShares != 1 || row.Captions != 1 || row.Previews != 1 || row.First == "" || row.First >= row.Last {
		t.Fatal(row)
	}
	data, err := json.Marshal(row)
	if err != nil || strings.Contains(string(data), "secret") {
		t.Fatal("source data crossed the helper boundary")
	}
}

func TestBridgeProjection(t *testing.T) {
	var info s.ThreadInfo
	err := json.Unmarshal([]byte(`{"id":"route","thread_title":"Contact","users":[{"interop_messaging_user_fbid":"1"},{"interop_messaging_user_fbid":"2","full_name":"Contact"}],"slide_messages":{"edges":[
 {"node":{"id":"remote","sender_fbid":"2","timestamp_ms":"1746061200000","text_body":"in"}},
 {"node":{"message_id":"own","sender_fbid":"1","timestamp_ms":"1746061201000","text_body":"out"}},
 {"node":{"id":"expired","timestamp_ms":"1746061200000","expiration_timestamp_ms":"1746061201000","text_body":"skip"}}
 ]}}`), &info)
	if err != nil {
		t.Fatal(err)
	}
	row := convert(&info, 1)
	if row.Peer != "2" || row.Group || len(row.Messages) != 2 || row.Messages[0].Mine || !row.Messages[1].Mine || row.Messages[0].Text != "in" {
		t.Fatal(row)
	}
}

func TestTargetedTextAndProfile(t *testing.T) {
	req := textRequest("thread", "안녕")
	if req.IGThreadIGID == nil || *req.IGThreadIGID != "thread" || req.Text.Value != "안녕" || req.OfflineThreadingID == "" || len(req.RecipientIGIDs) > 0 {
		t.Fatal("invalid text send")
	}
	var info s.ThreadInfo
	if err := json.Unmarshal([]byte(`{"id":"thread","users":[{"interop_messaging_user_fbid":"2","username":"alias","profile_pic_url":"https://example.org/private"}]}`), &info); err != nil {
		t.Fatal(err)
	}
	row := convert(&info, 1)
	data, _ := json.Marshal(row)
	if row.Username != "alias" || strings.Contains(string(data), "private") || thumbnail(t.Context(), row.imageURL) != nil {
		t.Fatal("invalid profile")
	}
}
