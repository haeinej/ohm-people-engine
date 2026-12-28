package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"go.mau.fi/util/dbutil"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"github.com/rs/zerolog"
	"github.com/skip2/go-qrcode"
	wa "go.mau.fi/mautrix-whatsapp/pkg/connector"

	b "maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/bridgeconfig"
	"maunium.net/go/mautrix/bridgev2/commands"
)

type update struct {
	Account   string     `json:"account,omitempty"`
	Avatar    string     `json:"avatar,omitempty"`
	Request   string     `json:"request,omitempty"`
	Kind      string     `json:"kind"`
	Chat      *chatDelta `json:"chat,omitempty"`
	Directory *directory `json:"directory,omitempty"`
	QR        string     `json:"qr,omitempty"`
}

func start(ctx context.Context, emit func(update)) (*b.Bridge, error) {
	db, err := openStore("", nil)
	if err != nil {
		return nil, err
	}
	return boot(ctx, db, emit, emit)
}

// Load the stored user before starting its connection. The login step must
// never be run for an existing companion just because the network is down.
func boot(ctx context.Context, db *dbutil.Database, emit, record func(update)) (*b.Bridge, error) {
	net := &inboxConnector{emit: record}
	net.Config.OSName = "ohm Mac"
	net.Config.BrowserName = "unknown"
	net.Config.DisplaynameTemplate = "{{.RedactedPhone}}"
	net.Config.DisableViewOnce = true
	net.Config.DisableStatusBroadcastSend = true
	net.Config.InitialAutoReconnect = true
	net.Config.HistorySync.DispatchWait = time.Minute
	if err := net.Config.PostProcess(); err != nil {
		return nil, err
	}
	cfg := &bridgeconfig.BridgeConfig{
		SplitPortals: true, PortalEventBuffer: 64, CommandPrefix: "!ohm",
		Permissions: bridgeconfig.PermissionConfig{owner: {Login: true, MaxLogins: 1}},
	}
	br := b.NewBridge("whatsapp", db, zerolog.Nop(), cfg, &local{db: db.RawDB, emit: emit}, net, commands.NewProcessor)
	if err := br.StartConnectors(ctx); err != nil {
		db.Close()
		return nil, err
	}
	return br, nil
}

func pair(ctx context.Context, br *b.Bridge, user *b.User, probe bool, emit func(update)) error {
	login, err := br.Network.CreateLogin(ctx, user, wa.LoginFlowIDQR)
	if err != nil {
		return err
	}
	emit(update{Kind: "ready"})
	step, err := login.Start(ctx)
	if err != nil {
		login.Cancel()
		return err
	}
	for err == nil && step != nil && step.StepID == wa.LoginStepIDQR {
		if step.DisplayAndWaitParams == nil || step.DisplayAndWaitParams.Data == "" {
			login.Cancel()
			return errors.New("empty QR")
		}
		if probe {
			login.Cancel()
			emit(update{Kind: "qr_verified"})
			return nil
		}
		emit(update{Kind: "qr", QR: step.DisplayAndWaitParams.Data})
		step, err = login.(b.LoginProcessDisplayAndWait).Wait(ctx)
	}
	if err != nil {
		if errors.Is(err, wa.ErrLoginTimeout) {
			emit(update{Kind: "expired"})
			return nil
		}
		return err
	}
	if step == nil || step.Type != b.LoginStepTypeComplete || step.CompleteParams == nil {
		login.Cancel()
		return errors.New("unsupported login step")
	}

	return nil
}

func run(ctx context.Context, db *dbutil.Database, probe bool, commands <-chan command, emit func(update)) error {
	defer db.Close()
	inbox, err := newCache(db.RawDB, emit)
	if err != nil {
		return err
	}
	revoked := make(chan struct{}, 1)
	status := func(u update) {
		if u.Kind == "unlinked" {
			select {
			case revoked <- struct{}{}:
			default:
			}
			return
		}
		emit(u)
	}
	br, err := boot(ctx, db, status, inbox.record)
	if err != nil {
		return fmt.Errorf("startup: %w", err)
	}
	defer br.StopWithTimeout(3 * time.Second)
	user, err := br.GetUserByMXID(ctx, owner)
	if err != nil {
		return err
	}
	restoring := user.GetDefaultLogin() != nil
	if !probe && restoring == (os.Getenv("PEOPLE_PAIR") == "1") {
		return errors.New("invalid pairing mode")
	}
	if restoring {
		emit(update{Kind: "restoring"})
	} else {
		// Never merge cached data from a missing or previously removed login.
		if _, err = db.RawDB.Exec("DELETE FROM ohm_chat; DELETE FROM ohm_directory;"); err != nil {
			return err
		}
	}
	if err = br.StartLogins(ctx); err != nil {
		return err
	}
	go br.PostStart(ctx)
	if !restoring {
		if err = pair(ctx, br, user, probe, emit); err != nil {
			return err
		}
	}
	login := user.GetDefaultLogin()
	if login == nil || probe {
		return nil
	}
	if orbitMode() {
		emit(update{Kind: "identity", Account: string(login.ID)})
		if restoring {
			if err = inbox.replay(ctx); err != nil {
				return err
			}
		}
	}
	client := login.Client.(*wa.WhatsAppClient).Client
	if client == nil {
		return errRevoked
	}
	if client.IsLoggedIn() {
		emit(update{Kind: "online"})
	} else {
		emit(update{Kind: "offline"})
	}
	seen := map[string]bool{}
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-revoked:
			return errRevoked
		case cmd := <-commands:
			if ctx.Err() != nil {
				return nil
			}
			switch cmd.Kind {
			case "portrait", "history":
				if orbitMode() && client.IsLoggedIn() && client.IsConnected() {
					go inbox.fetch(ctx, client, cmd)
				}
			case "send", "react", "reply", "pin", "unpin", "pinChat", "unpinChat", "archiveChat", "restoreChat":
				if !seen[cmd.Request] {
					seen[cmd.Request] = true
					inbox.send(ctx, client, cmd)
				}
			}
		}
	}
}

var (
	errRevoked   = errors.New("device unlinked")
	errRemoved   = errors.New("logged out")
	errLocalOnly = errors.New("local sign-out only")
)

func orbitMode() bool { return len(os.Args) == 2 && os.Args[1] == "--orbit" }
func serve(ctx context.Context, scan *bufio.Scanner, emit func(update)) string {
	var secret []byte
	var path string
	probe := os.Args[1] == "--probe"
	if os.Args[1] == "--session" || orbitMode() {
		if !scan.Scan() {
			return "failed"
		}
		var err error
		secret, err = base64.StdEncoding.DecodeString(scan.Text())
		if err != nil || len(secret) != 32 {
			return "storage_error"
		}
		dir := os.Getenv("PEOPLE_PROFILE")
		lock, err := lockStore(dir)
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return "busy"
		}
		if err != nil {
			return "storage_error"
		}
		defer lock.Close()
		path = filepath.Join(dir, "companion.db")
	}
	db, err := openStore(path, secret)
	if err != nil {
		return "storage_error"
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	cmds := make(chan command, 16)
	if !probe {
		go func() {
			defer cancel()
			for scan.Scan() {
				var cmd command
				if json.Unmarshal(scan.Bytes(), &cmd) != nil {
					return
				}
				select {
				case cmds <- cmd:
				case <-ctx.Done():
					return
				}
			}
		}()
	}
	err = run(ctx, db, probe, cmds, emit)
	if err == errRemoved || err == errLocalOnly || err == errRevoked {
		if err == errLocalOnly {
			return "check_devices"
		}
		if err == errRevoked {
			return "unlinked"
		}
		return "removed"
	}
	if err != nil && ctx.Err() == nil {
		return "failed"
	}
	return ""
}

func main() {
	if !orbitMode() {
		os.Exit(2)
	}
	syscall.Umask(0077)
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	var write sync.Mutex
	out := json.NewEncoder(os.Stdout)
	emit := func(u update) {
		write.Lock()
		defer write.Unlock()
		if orbitMode() && u.Kind == "qr" {
			png, err := qrcode.Encode(u.QR, qrcode.Medium, 320)
			if err != nil {
				cancel()
				return
			}
			u.QR = base64.StdEncoding.EncodeToString(png)
		}
		if out.Encode(u) != nil {
			cancel()
		}
	}
	scan := bufio.NewScanner(os.Stdin)
	scan.Buffer(nil, 256*1024)
	if kind := serve(ctx, scan, emit); kind != "" {
		emit(update{Kind: kind})
		if kind == "failed" || kind == "storage_error" {
			os.Exit(1)
		}
	}
}
