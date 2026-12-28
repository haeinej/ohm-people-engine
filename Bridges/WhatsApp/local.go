// This is a one-user, receive-only bridgev2 sink for the Mac preview.
// Matrix types stay inside the helper. There is no HTTP client or homeserver
// on this side of the bridge. The inbox consumes WhatsApp events in inbox.go.
package main

import (
	"context"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync/atomic"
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
	db   *sql.DB
	emit func(update)
	seq  atomic.Uint64
}
type actor struct {
	*local
	mxid id.UserID
}

func (l *local) Init(*b.Bridge) {}
func (l *local) Start(ctx context.Context) error {
	_, err := l.db.ExecContext(ctx, "CREATE TEMP TABLE received (event_id TEXT PRIMARY KEY)")
	return err
}
func (*local) PreStop()           {}
func (*local) Stop()              {}
func (*local) ServerName() string { return "ohm.local" }
func (*local) GetCapabilities() *b.MatrixCapabilities {
	return &b.MatrixCapabilities{AutoJoinInvites: true}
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
	return id.UserID("@wa_" + key(string(u)) + ":ohm.local")
}
func (*local) ParseGhostMXID(u id.UserID) (n.UserID, bool) {
	s, ok := strings.CutPrefix(string(u), "@wa_")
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
func (*local) SendMessageStatus(context.Context, *b.MessageStatus, *b.MessageStatusEventInfo) {}
func (*local) GetPowerLevels(context.Context, id.RoomID) (*event.PowerLevelsEventContent, error) {
	return &event.PowerLevelsEventContent{}, nil
}
func (*local) GetMembers(context.Context, id.RoomID) (map[id.UserID]*event.MemberEventContent, error) {
	return map[id.UserID]*event.MemberEventContent{}, nil
}
func (*local) GetMemberInfo(context.Context, id.RoomID, id.UserID) (*event.MemberEventContent, error) {
	return &event.MemberEventContent{Membership: event.MembershipJoin}, nil
}
func (*local) BatchSend(context.Context, id.RoomID, *mautrix.ReqBeeperBatchSend, []*b.MatrixSendExtra) (*mautrix.RespBeeperBatchSend, error) {
	return nil, unsupported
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
	return &mautrix.RespSendEvent{EventID: id.EventID(fmt.Sprintf("$local%d", a.seq.Add(1)))}
}
func (a actor) SendMessage(ctx context.Context, room id.RoomID, t event.Type, c *event.Content, x *b.MatrixSendExtra) (*mautrix.RespSendEvent, error) {
	resp := a.next()
	if t != event.EventMessage || c == nil {
		return resp, nil
	}
	msg, ok := c.Parsed.(*event.MessageEventContent)
	if !ok || msg.MsgType != event.MsgText || msg.RelatesTo.GetReplaceID() != "" {
		return resp, nil
	}
	if x != nil && x.MessageMeta != nil && x.MessageMeta.ID != "" {
		resp.EventID = a.GenerateDeterministicEventID(room, n.PortalKey{}, x.MessageMeta.ID, x.MessageMeta.PartID)
	}
	res, err := a.db.ExecContext(ctx, "INSERT OR IGNORE INTO received VALUES (?)", resp.EventID)
	if err != nil {
		return nil, err
	}
	if rows, _ := res.RowsAffected(); rows == 1 {
		a.emit(update{Kind: "text"})
	}
	return resp, nil
}
func (a actor) CreateRoom(_ context.Context, r *mautrix.ReqCreateRoom) (id.RoomID, error) {
	if r.BeeperLocalRoomID != "" {
		return r.BeeperLocalRoomID, nil
	}
	return id.RoomID(fmt.Sprintf("!temp%d:ohm.local", a.seq.Add(1))), nil
}

// No room or profile UI, media storage, or outgoing actions in this experiment.
func (a actor) SendState(context.Context, id.RoomID, event.Type, string, *event.Content, time.Time) (*mautrix.RespSendEvent, error) {
	return a.next(), nil
}
func (actor) MarkRead(context.Context, id.RoomID, id.EventID, time.Time) error         { return nil }
func (actor) MarkUnread(context.Context, id.RoomID, bool) error                        { return nil }
func (actor) MarkTyping(context.Context, id.RoomID, b.TypingType, time.Duration) error { return nil }
func (actor) SetDisplayName(context.Context, string) error                             { return nil }
func (actor) SetAvatarURL(context.Context, id.ContentURIString) error                  { return nil }
func (actor) SetExtraProfileMeta(context.Context, any) error                           { return nil }
func (actor) SetProfile(context.Context, any) error                                    { return nil }
func (actor) DeleteRoom(context.Context, id.RoomID, bool) error                        { return nil }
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
