// Single local bridgev2 adapter. All rooms and events stay inside the local worker.
package main

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"maunium.net/go/mautrix"
	b "maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	n "maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/bridgev2/status"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
)

const owner = "@me:ohm.local"

var unsupported = errors.New("unavailable in the local preview")

type local struct {
	db      *sql.DB
	emit    func(update)
	pending sync.Map
	mux     http.ServeMux
}
type actor struct {
	*local
	mxid id.UserID
}

func (l *local) Init(*b.Bridge) {}
func (l *local) Start(ctx context.Context) error {
	_, err := l.db.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS ohm_room (id TEXT PRIMARY KEY,title TEXT,is_group INTEGER);
 CREATE TABLE IF NOT EXISTS ohm_name (id TEXT PRIMARY KEY,name TEXT);
 CREATE TABLE IF NOT EXISTS ohm_event (room TEXT,id TEXT,data BLOB,PRIMARY KEY(room,id));
 CREATE TABLE IF NOT EXISTS ohm_heart (room TEXT,target TEXT,event TEXT,PRIMARY KEY(room,target));`)
	return err
}
func (*local) PreStop()           {}
func (*local) Stop()              {}
func (*local) ServerName() string { return "ohm.local" }
func (*local) GetCapabilities() *b.MatrixCapabilities {
	return &b.MatrixCapabilities{AutoJoinInvites: true, BatchSending: true}
}
func (l *local) BotIntent() b.MatrixAPI             { return actor{l, "@bridge:ohm.local"} }
func (l *local) GhostIntent(u n.UserID) b.MatrixAPI { return actor{l, l.FormatGhostMXID(u)} }
func (l *local) NewUserIntent(_ context.Context, u id.UserID, _ string) (b.MatrixAPI, string, error) {
	if u != owner {
		return nil, "", unsupported
	}
	return actor{l, u}, "", nil
}
func (*local) FormatGhostMXID(u n.UserID) id.UserID {
	return id.UserID("@peer_" + key(string(u)) + ":ohm.local")
}
func (*local) ParseGhostMXID(u id.UserID) (n.UserID, bool) {
	s, ok := strings.CutPrefix(string(u), "@peer_")
	if !ok {
		return "", false
	}
	s, ok = strings.CutSuffix(s, ":ohm.local")
	raw, err := base64.RawURLEncoding.DecodeString(s)
	return n.UserID(raw), ok && err == nil && len(raw) > 0
}
func key(parts ...string) string {
	for i, p := range parts {
		parts[i] = base64.RawURLEncoding.EncodeToString([]byte(p))
	}
	return strings.Join(parts, ".")
}
func (*local) GenerateDeterministicRoomID(p n.PortalKey) id.RoomID {
	return id.RoomID("!" + key(string(p.ID), string(p.Receiver)) + ":ohm.local")
}
func (*local) GenerateDeterministicEventID(room id.RoomID, _ n.PortalKey, m n.MessageID, p n.PartID) id.EventID {
	return id.EventID("$m" + key(string(room), string(m), string(p)))
}
func (*local) GenerateReactionEventID(room id.RoomID, msg *database.Message, u n.UserID, e n.EmojiID) id.EventID {
	return id.EventID("$r" + key(string(room), string(msg.MXID), string(u), string(e)))
}
func (l *local) SendBridgeStatus(_ context.Context, s *status.BridgeState) error {
	switch s.StateEvent {
	case status.StateConnected:
		l.emit(update{Kind: "online"})
	case status.StateTransientDisconnect, status.StateUnknownError:
		l.emit(update{Kind: "offline"})
	case status.StateBadCredentials, status.StateLoggedOut:
		l.emit(update{Kind: "unlinked"})
	}
	return nil
}

func (*local) GetPowerLevels(context.Context, id.RoomID) (*event.PowerLevelsEventContent, error) {
	return &event.PowerLevelsEventContent{}, nil
}
func (*local) GetMembers(context.Context, id.RoomID) (map[id.UserID]*event.MemberEventContent, error) {
	return map[id.UserID]*event.MemberEventContent{}, nil
}
func (*local) GetMemberInfo(context.Context, id.RoomID, id.UserID) (*event.MemberEventContent, error) {
	return &event.MemberEventContent{Membership: event.MembershipJoin}, nil
}
func (*local) GenerateContentURI(context.Context, n.MediaID) (id.ContentURIString, error) {
	return "", unsupported
}
func (*local) ParseContentURI(context.Context, id.ContentURIString) (n.MediaID, error) {
	return nil, unsupported
}

func (a actor) GetMXID() id.UserID   { return a.mxid }
func (a actor) IsDoublePuppet() bool { return a.mxid == owner }
func (a actor) next() *mautrix.RespSendEvent {
	return &mautrix.RespSendEvent{EventID: id.EventID(fmt.Sprintf("$local%x", rand.Text()))}
}
func (actor) MarkRead(context.Context, id.RoomID, id.EventID, time.Time) error         { return nil }
func (actor) MarkUnread(context.Context, id.RoomID, bool) error                        { return nil }
func (actor) MarkTyping(context.Context, id.RoomID, b.TypingType, time.Duration) error { return nil }
func (actor) SetAvatarURL(context.Context, id.ContentURIString) error                  { return nil }
func (actor) SetExtraProfileMeta(context.Context, any) error                           { return nil }
func (actor) SetProfile(context.Context, any) error                                    { return nil }
func (actor) EnsureJoined(context.Context, id.RoomID, ...b.EnsureJoinedParams) error   { return nil }
func (actor) EnsureInvited(context.Context, id.RoomID, id.UserID) error                { return nil }
func (actor) TagRoom(context.Context, id.RoomID, event.RoomTag, bool) error            { return nil }
func (actor) MuteRoom(context.Context, id.RoomID, time.Time) error                     { return nil }
func (actor) GetEvent(context.Context, id.RoomID, id.EventID) (*event.Event, error) {
	return nil, unsupported
}
func (actor) DownloadMedia(context.Context, id.ContentURIString, *event.EncryptedFileInfo) ([]byte, error) {
	return nil, unsupported
}
func (actor) DownloadMediaToFile(context.Context, id.ContentURIString, *event.EncryptedFileInfo, bool, func(*os.File) error) error {
	return unsupported
}
func (actor) UploadMedia(context.Context, id.RoomID, []byte, string, string) (id.ContentURIString, *event.EncryptedFileInfo, error) {
	return "", nil, unsupported
}
func (actor) UploadMediaStream(context.Context, id.RoomID, int64, bool, b.FileStreamCallback) (id.ContentURIString, *event.EncryptedFileInfo, error) {
	return "", nil, unsupported
}

type line struct {
	ID, Body, Name, Sender, Reply string
	Time                          int64
	Mine, Delete, Edited          bool
}
type chat struct {
	ID, Title    string
	Group, Clear bool
	Messages     []line
}

func (l *local) room(ctx context.Context, room id.RoomID) (c chat, err error) {
	c.ID = string(room)
	err = l.db.QueryRowContext(ctx, "SELECT title,is_group FROM ohm_room WHERE id=?", room).Scan(&c.Title, &c.Group)
	return
}
func (a actor) CreateRoom(ctx context.Context, r *mautrix.ReqCreateRoom) (id.RoomID, error) {
	room := r.BeeperLocalRoomID
	if room == "" {
		room = id.RoomID("!" + rand.Text() + ":ohm.local")
	}
	_, err := a.db.ExecContext(ctx, "INSERT OR REPLACE INTO ohm_room VALUES(?,?,?)", room, r.Name, !r.IsDirect)
	return room, err
}
func (a actor) DeleteRoom(ctx context.Context, room id.RoomID, puppets bool) error {
	if puppets {
		return nil
	}
	for _, table := range []string{"ohm_event", "ohm_heart", "ohm_room"} {
		column := "room"
		if table == "ohm_room" {
			column = "id"
		}
		if _, err := a.db.ExecContext(ctx, "DELETE FROM "+table+" WHERE "+column+"=?", room); err != nil {
			return err
		}
	}
	a.emit(update{Kind: "chat", Chat: &chat{ID: string(room), Clear: true}})
	return nil
}
func (a actor) SetDisplayName(ctx context.Context, name string) error {
	_, e := a.db.ExecContext(ctx, "INSERT OR REPLACE INTO ohm_name VALUES(?,?)", a.mxid, name)
	return e
}
func (a actor) SendState(ctx context.Context, room id.RoomID, t event.Type, _ string, c *event.Content, _ time.Time) (*mautrix.RespSendEvent, error) {
	if t == event.StateRoomName && c != nil {
		if name, ok := c.Parsed.(*event.RoomNameEventContent); ok {
			if _, err := a.db.ExecContext(ctx, "UPDATE ohm_room SET title=? WHERE id=?", name.Name, room); err != nil {
				return nil, err
			}
			if r, e := a.room(ctx, room); e == nil {
				a.emit(update{Kind: "chat", Chat: &r})
			}
		}
	}
	return a.next(), nil
}
func (l *local) record(ctx context.Context, room id.RoomID, m line) error {
	c, e := l.room(ctx, room)
	if e != nil {
		return e
	}
	data, e := json.Marshal(m)
	if e != nil {
		return e
	}
	_, e = l.db.ExecContext(ctx, "INSERT INTO ohm_event VALUES (?,?,?) ON CONFLICT(room,id) DO UPDATE SET data=excluded.data WHERE json_extract(CAST(ohm_event.data AS TEXT),'$.Delete')=0", room, m.ID, data)
	if e == nil {
		c.Messages = []line{m}
		l.emit(update{Kind: "chat", Chat: &c})
	}
	return e
}
func (l *local) replay(ctx context.Context) error {
	rows, e := l.db.QueryContext(ctx, "SELECT r.id,r.title,r.is_group,e.data FROM ohm_room r JOIN ohm_event e ON r.id=e.room ORDER BY r.id,e.rowid")
	if e != nil {
		return e
	}
	defer rows.Close()
	var current *chat
	for rows.Next() {
		var c chat
		var d []byte
		var m line
		if e = rows.Scan(&c.ID, &c.Title, &c.Group, &d); e != nil {
			return e
		}
		if e = json.Unmarshal(d, &m); e != nil {
			return e
		}
		if current == nil || current.ID != c.ID || len(current.Messages) >= 100 {
			if current != nil {
				l.emit(update{Kind: "chat", Chat: current})
			}
			current = &c
		}
		current.Messages = append(current.Messages, m)
	}
	if current != nil {
		l.emit(update{Kind: "chat", Chat: current})
	}
	return rows.Err()
}
func (a actor) SendMessage(ctx context.Context, room id.RoomID, t event.Type, c *event.Content, x *b.MatrixSendExtra) (*mautrix.RespSendEvent, error) {
	resp := a.next()
	if c == nil {
		return resp, nil
	}
	if t == event.EventRedaction {
		if data, ok := c.Parsed.(*event.RedactionEventContent); ok && data.Redacts != "" {
			return resp, a.record(ctx, room, line{ID: string(data.Redacts), Delete: true})
		}
	}
	if t != event.EventMessage {
		return resp, nil
	}
	msg, ok := c.Parsed.(*event.MessageEventContent)
	if !ok || (msg.BeeperDisappearingTimer != nil && msg.BeeperDisappearingTimer.Timer.Duration > 0) {
		return resp, nil
	}
	when := time.Now()
	if x != nil {
		if !x.Timestamp.IsZero() {
			when = x.Timestamp
		}
		if x.MessageMeta != nil && x.MessageMeta.ID != "" {
			resp.EventID = a.GenerateDeterministicEventID(room, n.PortalKey{}, x.MessageMeta.ID, x.MessageMeta.PartID)
		}
	}
	m := line{ID: string(resp.EventID), Time: when.Unix(), Mine: a.mxid == owner, Sender: string(a.mxid), Body: msg.Body, Reply: string(msg.GetReplyTo())}
	if replace := msg.RelatesTo.GetReplaceID(); replace != "" {
		m.ID = string(replace)
		m.Edited = true
		if msg.NewContent != nil {
			m.Body = msg.NewContent.Body
		}
	}
	if m.Body == "" {
		return resp, nil
	}
	_ = a.db.QueryRowContext(ctx, "SELECT name FROM ohm_name WHERE id=?", a.mxid).Scan(&m.Name)
	return resp, a.record(ctx, room, m)
}
func (l *local) BatchSend(ctx context.Context, room id.RoomID, req *mautrix.ReqBeeperBatchSend, extras []*b.MatrixSendExtra) (*mautrix.RespBeeperBatchSend, error) {
	result := &mautrix.RespBeeperBatchSend{}
	for i, e := range req.Events {
		var x *b.MatrixSendExtra
		if i < len(extras) {
			x = extras[i]
		}
		if x == nil {
			x = &b.MatrixSendExtra{Timestamp: time.UnixMilli(e.Timestamp)}
		}
		res, err := (actor{l, e.Sender}).SendMessage(ctx, room, e.Type, &e.Content, x)
		if err != nil {
			return nil, err
		}
		result.EventIDs = append(result.EventIDs, res.EventID)
	}
	return result, nil
}

// LINE checks for this interface at startup. No socket is opened or advertised.
func (l *local) GetPublicAddress() string  { return "" }
func (l *local) GetRouter() *http.ServeMux { return &l.mux }
