package main

import (
	"encoding/json"
	li "go.mau.fi/mautrix-linkedin/pkg/linkedingo"
	"testing"
)

func TestConversation(t *testing.T) {
	var c li.Conversation
	if err := json.Unmarshal([]byte(`{"entityUrn":"urn:li:test:conversation","conversationParticipants":[{"entityUrn":"urn:li:p:me"},{"entityUrn":"urn:li:p:peer","participantType":{"member":{"firstName":{"text":"A"},"profileUrl":"https://www.linkedin.com/in/test/"}}}],"messages":{"elements":[{"entityUrn":"urn:li:m:m1","body":{"text":"Hi"},"sender":{"entityUrn":"urn:li:p:me"},"deliveredAt":1700000000000}]}}`), &c); err != nil {
		t.Fatal(err)
	}
	d, _ := project(c, "me")
	if d["peer"] != "peer" || d["username"] != "test" || d["title"] != "A" || d["messages"].([]data)[0]["mine"] != true {
		t.Fatal("incorrect routing")
	}
	c.State = li.ConversationStatePending
	d, _ = project(c, "me")
	if d["readOnly"] != true {
		t.Fatal("pending request is writable")
	}
}
