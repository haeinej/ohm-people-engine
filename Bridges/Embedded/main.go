package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/rs/zerolog"
	twitter "go.mau.fi/mautrix-twitter/pkg/connector"
	"go.mau.fi/util/dbutil"
	"gopkg.in/yaml.v3"
	b "maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/bridgeconfig"
	"maunium.net/go/mautrix/bridgev2/commands"
	n "maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"
)

var flows = map[string]string{
	"signal": "qr", "gmessages": "qr", "line": "dev.highest.matrix.line.qr_login",
	"slack": "email", "reddit": "fi.mau.reddit.password",
	"twitter": "cookies", "meta": "messenger-lite", "bluesky": "password",
}

var challenge = errors.New("provider verification required")
var workspaceSSO = errors.New("workspace browser login required")

func pairingFlow(network, option string) (string, error) {
	if option == "" {
		return flows[network], nil
	}
	if network == "meta" && option == "facebook" {
		return "facebook", nil
	}
	if network == "slack" && option == "app" {
		return "app", nil
	}
	return "", unsupported
}

func loginReason(err error) string {
	var failure b.RespError
	switch {
	case errors.Is(err, challenge):
		return "challenge"
	case errors.Is(err, workspaceSSO):
		return "workspace"
	case errors.Is(err, unsupported):
		return "unsupported"
	case errors.As(err, &failure):
		switch string(failure.LoginErrorKind) {
		case "user_input", "user_account", "remote_limit", "abandoned", "unsupported":
			return string(failure.LoginErrorKind)
		}
	}
	return "connection"
}

type field struct {
	ID, Name, Type, Default string
	Labels                  []string
	Optional                bool
	Options                 []string
}
type update struct {
	Kind    string  `json:"kind"`
	Account string  `json:"account,omitempty"`
	Request string  `json:"request,omitempty"`
	Chat    *chat   `json:"chat,omitempty"`
	Display string  `json:"display,omitempty"`
	Fields  []field `json:"fields,omitempty"`
	Hint    string  `json:"hint,omitempty"`
}
type command struct {
	Kind, Request, To, Body, Anchor string
	Remove                          bool
	Input                           map[string]string
}

func boot(ctx context.Context, network string, db *dbutil.Database, l *local) (*b.Bridge, error) {
	factory, ok := factories[network]
	if !ok {
		return nil, unsupported
	}
	connector := factory()
	defaults, config, _ := connector.GetConfig()
	if network == "line" {
		defaults = "qr_login: true\n"
	}
	if config != nil {
		if err := yaml.Unmarshal([]byte(defaults), config); err != nil {
			return nil, err
		}
		if post, ok := config.(interface{ PostProcess() error }); ok {
			if err := post.PostProcess(); err != nil {
				return nil, err
			}
		}
	}
	cfg := &bridgeconfig.BridgeConfig{
		SplitPortals: true, PortalEventBuffer: 64, PrivateChatPortalMeta: true, CommandPrefix: "!ohm",
		Permissions: bridgeconfig.PermissionConfig{owner: {Login: true, MaxLogins: 1, DoublePuppet: true, SendEvents: true}},
		Backfill:    bridgeconfig.BackfillConfig{Enabled: true, MaxInitialMessages: 60, MaxCatchupMessages: 100, UnreadHoursThreshold: 24},
	}
	br := b.NewBridge(n.BridgeID(network), db, zerolog.Nop(), cfg, l, connector, commands.NewProcessor)
	if err := br.StartConnectors(ctx); err != nil {
		return nil, err
	}
	return br, nil
}
func webStep(network, id, address string) (string, string, []string, error) {
	if network == "twitter" {
		if id == twitter.LoginStepIDAccountAccess {
			return "", "", nil, twitter.ErrLoginAccountLocked
		}
		if id == twitter.LoginStepIDCookies && address == "https://x.com/i/flow/login" {
			return "xWeb", "", []string{"auth_token", "ct0"}, nil
		}
	}
	if network == "meta" {
		fields := []string{"xs", "c_user", "datr"}
		if (id == "fi.mau.meta.cookies" || id == "fi.mau.meta.phone_cookies") && address == "https://www.facebook.com/" {
			return "metaWeb", "facebook.com", fields, nil
		}
		if id == "fi.mau.meta.inbox_cookies" && address == "https://www.messenger.com/?no_redirect=true" {
			return "metaWeb", "messenger.com", fields, nil
		}
	}
	if network == "slack" && id == "fi.mau.slack.login.workspace_browser" {
		return "", "", nil, workspaceSSO
	}
	if (network == "slack" || network == "reddit") && strings.Contains(id, "captcha") {
		return "", "", nil, challenge
	}
	return "", "", nil, unsupported
}

func pair(ctx context.Context, network string, login b.LoginProcess, commands <-chan command, emit func(update)) error {
	step, err := login.Start(ctx)
	complete := false
	defer func() {
		if !complete {
			login.Cancel()
		}
	}()
	for err == nil && step != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		switch step.Type {
		case b.LoginStepTypeComplete:
			complete = step.CompleteParams != nil
			if !complete {
				return unsupported
			}
			return nil
		case b.LoginStepTypeDisplayAndWait:
			p := step.DisplayAndWaitParams
			w, ok := login.(b.LoginProcessDisplayAndWait)
			if !ok || p == nil {
				return unsupported
			}
			emit(update{Kind: "display", Display: p.Data, Hint: string(p.Type)})
			step, err = w.Wait(ctx)
		case b.LoginStepTypeCookies:
			// No access to saved browser profiles or connector scripts. Only
			// dedicated login windows with explicit confirmation may proceed.
			in, ok := login.(b.LoginProcessCookies)
			if !ok || step.CookiesParams == nil {
				return unsupported
			}
			kind, host, fields, errStep := webStep(network, step.StepID, step.CookiesParams.URL)
			if errStep != nil {
				return errStep
			}
			emit(update{Kind: kind, Hint: host})
			select {
			case <-ctx.Done():
				return ctx.Err()
			case cmd, open := <-commands:
				if !open || cmd.Kind != kind || len(cmd.Input) != len(fields) {
					return unsupported
				}
				for _, key := range fields {
					if cmd.Input[key] == "" {
						return unsupported
					}
				}
				step, err = in.SubmitCookies(ctx, cmd.Input)
			}
		case b.LoginStepTypeUserInput:
			if network == "twitter" && step.StepID != twitter.LoginStepJuiceboxPIN {
				return unsupported
			}
			p := step.UserInputParams
			in, ok := login.(b.LoginProcessUserInput)
			if !ok || p == nil || len(p.Fields) == 0 || len(p.Fields) > 12 {
				return unsupported
			}
			var fields []field
			for _, f := range p.Fields {
				if string(f.Type) == "captcha_code" {
					return unsupported
				}
				v := field{ID: f.ID, Name: f.Name.String(), Type: string(f.Type), Default: f.DefaultValue, Optional: f.Optional}
				if network == "bluesky" && v.ID == "domain" {
					v.Default = "bsky.social"
				}
				for _, option := range f.Options {
					v.Options = append(v.Options, option.Value)
					v.Labels = append(v.Labels, option.Label.String())
				}
				fields = append(fields, v)
			}
			emit(update{Kind: "input", Fields: fields, Hint: step.Instructions.String()})
			select {
			case <-ctx.Done():
				return ctx.Err()
			case cmd := <-commands:
				if cmd.Kind != "input" {
					return unsupported
				}
				submitted := make(map[string]string)
				for _, f := range fields {
					v := cmd.Input[f.ID]
					if (!f.Optional && v == "") || (v != "" && f.Type == "select" && !slices.Contains(f.Options, v)) {
						return unsupported
					}
					if network == "bluesky" && f.ID == "domain" && v != "bsky.social" {
						return unsupported
					}
					submitted[f.ID] = v
				}
				step, err = in.SubmitUserInput(ctx, submitted)
			}
		default:
			return unsupported
		}
	}
	if err == nil {
		return unsupported
	}
	return err
}
func (l *local) SendMessageStatus(ctx context.Context, s *b.MessageStatus, info *b.MessageStatusEventInfo) {
	if info == nil || s == nil {
		return
	}
	if s.Status != event.MessageStatusSuccess && s.Status != event.MessageStatusFail && s.Status != event.MessageStatusRetriable {
		return
	}
	value, found := l.pending.LoadAndDelete(info.SourceEventID)
	if !found {
		return
	}
	cmd := value.(command)
	result := "rejected"
	if s.Status == event.MessageStatusSuccess {
		result = "sent"
		if cmd.Kind == "react" {
			if cmd.Remove {
				_, _ = l.db.ExecContext(ctx, "DELETE FROM ohm_heart WHERE room=? AND target=?", cmd.To, cmd.Anchor)
			} else {
				_, _ = l.db.ExecContext(ctx, "INSERT OR REPLACE INTO ohm_heart VALUES(?,?,?)", cmd.To, cmd.Anchor, info.SourceEventID)
			}
		} else {
			_ = l.record(ctx, info.RoomID, line{ID: string(info.SourceEventID), Body: cmd.Body, Time: time.Now().Unix(), Mine: true, Sender: owner, Reply: cmd.Anchor})
		}
	}
	l.emit(update{Kind: result, Request: cmd.Request})
}
func (l *local) send(ctx context.Context, br *b.Bridge, c command) {
	reject := func() { l.emit(update{Kind: "rejected", Request: c.Request}) }
	if c.Request == "" || len(c.Request) > 64 || len([]rune(c.Body)) > 4096 {
		reject()
		return
	}
	room := id.RoomID(c.To)
	if _, err := l.room(ctx, room); err != nil {
		reject()
		return
	}
	if c.Kind == "reply" || c.Kind == "react" {
		var found int
		if l.db.QueryRowContext(ctx, "SELECT 1 FROM ohm_event WHERE room=? AND id=? AND json_extract(CAST(data AS TEXT),'$.Delete')=0", room, c.Anchor).Scan(&found) != nil {
			reject()
			return
		}
	}
	e := &event.Event{ID: id.EventID("$out_" + c.Request), Sender: owner, RoomID: room, Timestamp: time.Now().UnixMilli()}
	switch c.Kind {
	case "send", "reply":
		if strings.TrimSpace(c.Body) == "" {
			reject()
			return
		}
		e.Type = event.EventMessage
		msg := &event.MessageEventContent{MsgType: event.MsgText, Body: c.Body}
		if c.Kind == "reply" {
			msg.GetRelatesTo().SetReplyTo(id.EventID(c.Anchor))
		}
		e.Content.Parsed = msg
	case "react":
		if c.Remove {
			if l.db.QueryRowContext(ctx, "SELECT event FROM ohm_heart WHERE room=? AND target=?", room, c.Anchor).Scan(&e.Redacts) != nil {
				reject()
				return
			}
			e.Type = event.EventRedaction
			e.Content.Parsed = &event.RedactionEventContent{Redacts: e.Redacts}
		} else {
			e.Type = event.EventReaction
			r := &event.ReactionEventContent{}
			r.GetRelatesTo().SetAnnotation(id.EventID(c.Anchor), "❤️")
			e.Content.Parsed = r
		}
	default:
		reject()
		return
	}
	if _, duplicate := l.pending.LoadOrStore(e.ID, c); duplicate {
		return
	}
	res := br.QueueMatrixEvent(ctx, e)
	if !res.Success && !res.Queued {
		if _, ok := l.pending.LoadAndDelete(e.ID); ok {
			reject()
		}
	}
	time.AfterFunc(time.Minute, func() { l.pending.Delete(e.ID) })
}
func run(ctx context.Context, network string, probe bool, scan *bufio.Scanner, emit func(update)) error {
	var path string
	var key []byte
	if !probe {
		dir := os.Getenv("PEOPLE_PROFILE")
		lock, err := lockStore(dir)
		if err != nil {
			return err
		}
		defer lock.Close()
		if !scan.Scan() {
			return unsupported
		}
		key, err = base64.StdEncoding.DecodeString(scan.Text())
		if err != nil || len(key) != 32 {
			return unsupported
		}
		path = filepath.Join(dir, "account.db")
	}
	db, err := openStore(path, key)
	if err != nil {
		return err
	}
	defer db.Close()
	l := &local{db: db.RawDB, emit: emit}
	br, err := boot(ctx, network, db, l)
	if err != nil {
		return err
	}
	defer br.StopWithTimeout(3 * time.Second)
	user, err := br.GetUserByMXID(ctx, owner)
	if err != nil {
		return err
	}
	if probe {
		_, err = br.Network.CreateLogin(ctx, user, flows[network])
		if err == nil {
			emit(update{Kind: "ready"})
		}
		return err
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	cmds := make(chan command, 4)
	go func() {
		defer cancel()
		for scan.Scan() {
			var c command
			if json.Unmarshal(scan.Bytes(), &c) != nil {
				return
			}
			select {
			case cmds <- c:
			case <-ctx.Done():
				return
			}
		}
	}()
	restore := user.GetDefaultLogin() != nil
	if restore == (os.Getenv("PEOPLE_PAIR") == "1") {
		return unsupported
	}
	if err = br.StartLogins(ctx); err != nil {
		return err
	}
	go br.PostStart(ctx)
	if !restore {
		flow, e := pairingFlow(network, os.Getenv("PEOPLE_LOGIN_OPTION"))
		if e != nil {
			return e
		}
		login, e := br.Network.CreateLogin(ctx, user, flow)
		if e != nil {
			return e
		}
		if e = pair(ctx, network, login, cmds, emit); e != nil {
			return e
		}
	}
	login := user.GetDefaultLogin()
	if login == nil || login.ID == "" {
		return unsupported
	}
	emit(update{Kind: "identity", Account: string(login.ID)})
	if restore {
		if err = l.replay(ctx); err != nil {
			return err
		}
	}
	seen := map[string]bool{}
	for {
		select {
		case <-ctx.Done():
			return nil
		case c := <-cmds:
			if c.Request != "" && !seen[c.Request] && ctx.Err() == nil {
				seen[c.Request] = true
				l.send(ctx, br, c)
			}
		}
	}
}
func main() {
	if len(os.Args) != 3 || factories[os.Args[2]] == nil || (os.Args[1] != "--probe" && os.Args[1] != "--device") {
		os.Exit(2)
	}
	probe := os.Args[1] == "--probe"
	syscall.Umask(0077)
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	var mu sync.Mutex
	out := json.NewEncoder(os.Stdout)
	emit := func(u update) {
		mu.Lock()
		defer mu.Unlock()
		if out.Encode(u) != nil || u.Kind == "unlinked" {
			cancel()
		}
	}
	scan := bufio.NewScanner(os.Stdin)
	scan.Buffer(nil, 256*1024)
	if err := run(ctx, os.Args[2], probe, scan, emit); err != nil {
		if probe {
			fmt.Fprintln(os.Stderr, err)
		}
		if os.Args[2] == "twitter" && !probe && os.Getenv("PEOPLE_PAIR") == "1" {
			reason := "connection"
			switch {
			case errors.Is(err, twitter.ErrLoginRateLimited):
				reason = "limited"
			case errors.Is(err, twitter.ErrLoginAccountLocked), errors.Is(err, twitter.ErrLoginBlocked):
				reason = "verify"
			case errors.Is(err, twitter.ErrLoginAccountSuspended):
				reason = "restricted"
			case errors.Is(err, twitter.ErrLoginBadCookies):
				reason = "session"
			case errors.Is(err, unsupported):
				reason = "step"
			}
			emit(update{Kind: "xLoginFailed", Hint: reason})
		} else if !probe && os.Getenv("PEOPLE_PAIR") == "1" {
			emit(update{Kind: "loginFailed", Hint: loginReason(err)})
		} else if errors.Is(err, unsupported) {
			emit(update{Kind: "unsupported"})
		} else {
			emit(update{Kind: "failed"})
		}
		os.Exit(1)
	}
}
