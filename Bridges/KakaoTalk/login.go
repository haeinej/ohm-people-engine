package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/frrad/mooo/internal/authstate"
	"github.com/frrad/mooo/internal/protocol/macweb"
	r "github.com/frrad/mooo/internal/protocol/registration"
	"github.com/skip2/go-qrcode"
)

var invalid = errors.New("invalid pairing")

type validator struct{}

func (validator) Validate(q r.QRPresentation) error {
	u, e := url.Parse(q.Payload)
	if e != nil || u.User != nil || u.Fragment != "" || u.Path != "/talk/account/qrCodeLogin/info.json" || !((u.Scheme == "https" && u.Host == "katalk.kakao.com") || (u.Scheme == "" && u.Host == "")) || q.ID == "" || strings.Contains(u.RawQuery, "&") {
		return invalid
	}
	name, value, found := strings.Cut(u.RawQuery, "=")
	decoded, err := url.PathUnescape(value)
	if !found || name != "id" || err != nil || decoded != q.ID {
		return invalid
	}
	return nil
}

type web struct {
	profile macweb.Profile
	client  *http.Client
}

func (w web) Do(req *http.Request) (*http.Response, error) {
	if err := r.ApplyMacClientHeaders(req, w.profile); err != nil {
		return nil, err
	}
	return w.client.Do(req)
}
func enroll(ctx context.Context, path string) error {
	ver, err := exec.Command("/usr/bin/sw_vers", "-productVersion").Output()
	if err != nil {
		return err
	}
	model, err := exec.Command("/usr/sbin/sysctl", "-n", "hw.model").Output()
	if err != nil {
		return err
	}
	store, err := authstate.Open(path)
	if _, statErr := os.Stat(path); errors.Is(statErr, os.ErrNotExist) {
		store, err = authstate.Create(path, authstate.Config{DeviceName: "ohm Mac", AppVersion: "26.8.0", OSVersion: strings.TrimSpace(string(ver)), DeviceModel: strings.TrimSpace(string(model))})

	}
	if err != nil {
		return err
	}
	state, err := store.Snapshot()
	if err != nil {
		return err
	}
	id := state.Identity
	uuid, err := id.WireDeviceUUID()
	if err != nil {
		return err
	}
	executor, err := r.NewHTTPExecutor(web{macweb.Profile{AppVersion: id.Metadata.AppVersion, OSVersion: id.Metadata.OSVersion, Language: "en"}, &http.Client{Timeout: 25 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}})
	if err != nil {
		return err
	}
	service, err := r.NewQRRegistrationService(executor, validator{})
	if err != nil {
		return err
	}
	// Refresh only unscanned, expired challenges. A declined login or an
	// expired verification code always requires a fresh user action.
	for attempt := 0; attempt < 4; attempt++ {
		err = func() error {
			challenge, err := service.Generate(ctx, r.QRGenerateRequest{Device: r.FullDevice{Name: id.DeviceName, UUID: uuid, OSVersion: id.Metadata.OSVersion, Model: id.Metadata.DeviceModel}})
			if err != nil {
				return err
			}
			qr, err := qrcode.Encode(challenge.Presentation.Payload, qrcode.Medium, 320)
			if err != nil {
				return err
			}
			emit(event{"kind": "qr", "qr": base64.StdEncoding.EncodeToString(qr)})
			delay := 3 * time.Second
			until := time.Now().Add(time.Duration(challenge.RemainingSeconds * float64(time.Second)))
			code := ""
			for time.Now().Before(until) {
				select {
				case <-ctx.Done():
					return ctx.Err()
				case <-time.After(delay):
				}
				if !time.Now().Before(until) {
					break
				}
				child, stop := context.WithDeadline(ctx, until)
				result, err := service.Poll(child, r.QRLoginRequest{ID: challenge.Presentation.ID, Device: r.UUIDOnlyDevice{UUID: uuid}})
				stop()
				if errors.Is(err, context.DeadlineExceeded) && !time.Now().Before(until) {
					break
				}
				if err != nil {
					return err
				}
				if n := result.NextRequestIntervalSeconds; n != nil {
					if *n < 1 || *n > 120 {
						return invalid
					}
					delay = time.Duration(*n) * time.Second
				}
				if result.Kind == r.QRPollSuccess && result.Success != nil {
					s := result.Success
					if s.UserID == nil || *s.UserID <= 0 || !sameOwner(state.Credentials, *s.UserID) {
						return invalid
					}
					a, _ := s.AccessToken.Value()
					refresh, _ := s.RefreshToken.Value()
					typ, _ := s.TokenType.Value()
					if a == "" || refresh == "" || typ == "" {
						return invalid
					}
					data := map[string]string{"refresh_token": refresh, "token_type": typ}
					if v, ok := s.AutoLoginAccountID.Value(); ok {
						data["auto_login_account_id"] = v
					}
					if v, ok := s.DisplayAccountID.Value(); ok {
						data["display_account_id"] = v
					}
					material, err := json.Marshal(data)
					if err != nil {
						return err
					}
					return store.InstallCredentials(authstate.Credentials{UserID: *s.UserID, AccessToken: a, AutoLoginMaterial: material})
				}
				if result.ServerError == nil {
					return invalid
				}
				switch result.ServerError.QROutcome() {
				case r.OutcomeUnregisteredDevice:
					if code == "" {
						until = time.Now().Add(time.Duration(result.DeviceAuthRemainingSeconds * float64(time.Second)))
					}
				case r.OutcomePending:
				default:
					return invalid
				}
				if c := result.DeviceAuthCode; len(c) == 4 && c != code {
					code = c
					emit(event{"kind": "code", "code": code, "expires": until.UnixMilli()})
				}
			}
			if code == "" {
				return expiredQR
			}
			emit(event{"kind": "expired"})
			return invalid
		}()
		if !errors.Is(err, expiredQR) || ctx.Err() != nil {
			return err
		}
	}
	emit(event{"kind": "expired"})
	return invalid
}

var expiredQR = errors.New("unscanned QR expired")

func sameOwner(prev *authstate.Credentials, next int64) bool {
	return prev == nil || prev.UserID == next
}
