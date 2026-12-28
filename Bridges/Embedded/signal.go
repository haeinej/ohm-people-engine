//go:build people_signal

package main

import (
	signal "go.mau.fi/mautrix-signal/pkg/connector"
	b "maunium.net/go/mautrix/bridgev2"
)

func init() {
	factories["signal"] = func() b.NetworkConnector { return &signal.SignalConnector{} }
}
