package main

import (
	"cmp"
	"context"
	"strings"
	"time"

	wa "go.mau.fi/mautrix-whatsapp/pkg/connector"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waHistorySync"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	b "maunium.net/go/mautrix/bridgev2"
)

// Install the reader before the newly paired device connects. Waiting for the
// login result here can lose WhatsApp's first bootstrap history notification.
type inboxConnector struct {
	wa.WhatsAppConnector
	emit func(update)
}

func (c *inboxConnector) LoadUserLogin(ctx context.Context, login *b.UserLogin) error {
	if err := c.WhatsAppConnector.LoadUserLogin(ctx, login); err != nil {
		return err
	}
	cli := login.Client.(*wa.WhatsAppClient).Client
	if cli == nil {
		return nil
	}
	// The bridge's Matrix backfill queue is disabled. Ask whatsmeow to emit its
	// native history events instead, on the very same authenticated connection.
	cli.ManualHistorySyncDownload = false
	r := reader{cli, c.emit}
	cli.AddEventHandler(r.handle)
	return nil
}

type reader struct {
	cli  *whatsmeow.Client
	emit func(update)
}
type chatDelta struct {
	Timer    *uint32
	Cleared  int64
	ID       string
	Title    string
	Time     int64
	Group    bool
	Locked   bool
	Clear    bool
	Messages []line
}
type line struct {
	Reply  string
	ID     string
	Time   int64
	Mine   bool
	Sender string
	Name   string
	Body   string
	Delete bool
	Edited bool
}
type directory struct {
	Aliases map[string]string
	Names   map[string]string
}

func newDirectory() *directory { return &directory{map[string]string{}, map[string]string{}} }
func (d *directory) pair(pn, lid string) {
	if strings.HasSuffix(pn, "@s.whatsapp.net") && strings.HasSuffix(lid, "@lid") {
		d.Aliases[lid] = pn
	}
}
func (d *directory) add(jid, name string) {
	if jid != "" && name != "" {
		d.Names[jid] = name
	}
}
func chat(jid types.JID) *chatDelta {
	jid = jid.ToNonAD()
	switch jid.Server {
	case types.DefaultUserServer, types.HiddenUserServer, types.GroupServer:
		if jid.User != "" && jid.User != "0" {
			return &chatDelta{ID: jid.String(), Group: jid.Server == types.GroupServer}
		}
	}
	return nil
}

func readLine(ev *events.Message) (line, bool) {
	info, m := ev.Info, ev.Message
	l := line{ID: info.ID, Time: info.Timestamp.Unix(), Mine: info.IsFromMe, Sender: info.Sender.ToNonAD().String(), Name: info.PushName, Edited: ev.IsEdit}
	if m == nil || l.ID == "" || l.Time <= 0 {
		return l, false
	}
	if p := m.GetProtocolMessage(); p != nil {
		l.ID = p.GetKey().GetID()
		if l.ID == "" {
			return l, false
		}
		switch p.GetType() {
		case waE2E.ProtocolMessage_REVOKE:
			l.Delete = true
			return l, true
		case waE2E.ProtocolMessage_MESSAGE_EDIT:
			m = p.GetEditedMessage()
			l.Edited = true
		default:
			return l, false
		}
	}
	web := ev.SourceWebMsg
	switch {
	case ev.IsViewOnce:
		l.Body = "View once"
	case ev.IsEphemeral || web.GetEphemeralDuration() != 0 || web.GetEphemeralExpirationTimestamp() != 0 ||
		m.GetExtendedTextMessage().GetContextInfo().GetExpiration() != 0 || m.GetImageMessage().GetContextInfo().GetExpiration() != 0 ||
		m.GetVideoMessage().GetContextInfo().GetExpiration() != 0 || m.GetDocumentMessage().GetContextInfo().GetExpiration() != 0:
		l.Body = "Disappearing message"
	case m.GetConversation() != "":
		l.Body = m.GetConversation()
	case m.GetExtendedTextMessage() != nil:
		l.Body = m.GetExtendedTextMessage().GetText()
		l.Reply = m.GetExtendedTextMessage().GetContextInfo().GetStanzaID()
	case m.GetImageMessage() != nil:
		l.Body = cmp.Or(m.GetImageMessage().GetCaption(), "Photo")
	case m.GetVideoMessage() != nil:
		l.Body = cmp.Or(m.GetVideoMessage().GetCaption(), "Video")
	case m.GetDocumentMessage() != nil:
		l.Body = cmp.Or(m.GetDocumentMessage().GetCaption(), m.GetDocumentMessage().GetFileName(), "Document")
	case m.GetAudioMessage() != nil:
		l.Body = "Audio"
	case m.GetStickerMessage() != nil:
		l.Body = "Sticker"
	case m.GetContactMessage() != nil:
		l.Body = "Contact"
	case m.GetLocationMessage() != nil:
		l.Body = "Location"
	}
	return l, strings.TrimSpace(l.Body) != ""
}

func (r reader) history(h *waHistorySync.HistorySync) {
	d := newDirectory()
	for _, a := range h.GetPhoneNumberToLidMappings() {
		d.pair(a.GetPnJID(), a.GetLidJID())
	}
	for _, a := range h.GetInlineContacts() {
		d.pair(a.GetPnJID(), a.GetLidJID())
		d.add(cmp.Or(a.GetPnJID(), a.GetLidJID()), cmp.Or(a.GetFullName(), a.GetFirstName()))
	}
	for _, a := range h.GetPushnames() {
		d.add(a.GetID(), a.GetPushname())
	}
	for _, c := range h.GetConversations() {
		d.pair(c.GetPnJID(), c.GetLidJID())
		d.pair(c.GetPnJID(), c.GetID())
		d.pair(c.GetID(), c.GetLidJID())
	}
	r.emit(update{Kind: "directory", Directory: d})
	for _, c := range h.GetConversations() {
		jid, err := types.ParseJID(c.GetID())
		if err != nil {
			continue
		}
		row := chat(jid)
		if row == nil {
			continue
		}
		if c.GetLocked() {
			row.Locked = true
			r.emit(update{Kind: "chat", Chat: row})
			continue
		}
		row.Timer = c.EphemeralExpiration
		row.Title = cmp.Or(c.GetName(), c.GetDisplayName(), c.GetUsername())
		row.Time = int64(max(c.GetConversationTimestamp(), c.GetLastMsgTimestamp()))
		for _, entry := range c.GetMessages() {
			web := entry.GetMessage()
			if web.GetMessage() == nil {
				continue
			}
			ev, err := r.cli.ParseWebMessage(jid, web)
			if err != nil {
				continue
			}
			if item, ok := readLine(ev); ok {
				row.Messages = append(row.Messages, item)
			}
		}
		r.emit(update{Kind: "chat", Chat: row})
	}
	if len(h.GetConversations()) > 0 {
		r.emit(update{Kind: "history"})
	}
}
func (r reader) handle(raw any) {
	var row *chatDelta
	switch e := raw.(type) {
	case *events.HistorySync:
		r.history(e.Data)
	case *events.Message:
		row = chat(e.Info.Chat)
		if row == nil {
			return
		}
		if p := e.Message.GetProtocolMessage(); p != nil && p.GetType() == waE2E.ProtocolMessage_EPHEMERAL_SETTING {
			timer := p.GetEphemeralExpiration()
			row.Timer = &timer
			break
		}
		msg, ok := readLine(e)
		if !ok {
			return
		}
		if !row.Group {
			other := e.Info.SenderAlt
			if msg.Mine {
				other = e.Info.RecipientAlt
			}
			if !other.IsEmpty() {
				d := newDirectory()
				d.pair(row.ID, other.ToNonAD().String())
				d.pair(other.ToNonAD().String(), row.ID)
				if len(d.Aliases) > 0 {
					r.emit(update{Kind: "directory", Directory: d})
				}
			}
		}
		row.Messages = []line{msg}
	case *events.Contact:
		if e.Action != nil && !e.FromFullSync {
			d := newDirectory()
			d.add(e.JID.ToNonAD().String(), cmp.Or(e.Action.GetFullName(), e.Action.GetFirstName()))
			d.pair(e.Action.GetPnJID(), e.Action.GetLidJID())
			r.emit(update{Kind: "directory", Directory: d})
		}
	case *events.AppStateSyncComplete:
		go r.contacts()
	case *events.GroupInfo:
		if e.Ephemeral != nil {
			row = chat(e.JID)
			if row != nil {
				row.Timer = &e.Ephemeral.DisappearingTimer
			}
		}
		if e.Name != nil {
			if row == nil {
				row = chat(e.JID)
			}
			if row != nil {
				row.Title = e.Name.Name
			}
		}
	case *events.DeleteForMe:
		row = chat(e.ChatJID)
		if row != nil {
			row.Messages = []line{{ID: e.MessageID, Delete: true}}
		}
	case *events.ClearChat:
		row = chat(e.JID)
		if row != nil {
			row.Clear = true
			row.Time = e.Timestamp.Unix()
		}
	case *events.DeleteChat:
		row = chat(e.JID)
		if row != nil {
			row.Clear = true
			row.Time = e.Timestamp.Unix()
		}
	}
	if row != nil {
		r.emit(update{Kind: "chat", Chat: row})
	}
}
func (r reader) contacts() {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	entries, err := r.cli.Store.Contacts.GetAllContacts(ctx)
	if err != nil {
		return
	}
	d := newDirectory()
	for k, v := range entries {
		d.add(k.ToNonAD().String(), cmp.Or(v.FullName, v.FirstName, v.BusinessName, v.PushName))
	}
	r.emit(update{Kind: "directory", Directory: d})
}
