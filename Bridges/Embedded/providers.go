package main

import (
	linepkg "github.com/beeper/line/pkg/connector"
	reddit "github.com/beeper/reddit/pkg/connector"
	bluesky "go.mau.fi/mautrix-bluesky/pkg/connector"
	gmessages "go.mau.fi/mautrix-gmessages/pkg/connector"
	meta "go.mau.fi/mautrix-meta/pkg/connector"
	slack "go.mau.fi/mautrix-slack/pkg/connector"
	twitter "go.mau.fi/mautrix-twitter/pkg/connector"
	b "maunium.net/go/mautrix/bridgev2"
)

var factories = map[string]func() b.NetworkConnector{
	"gmessages": func() b.NetworkConnector { return &gmessages.GMConnector{} },
	"slack":     func() b.NetworkConnector { return &slack.SlackConnector{} },
	"line":      func() b.NetworkConnector { return &linepkg.LineConnector{} },
	"reddit":    func() b.NetworkConnector { return &reddit.RedditConnector{} },
	"twitter":   func() b.NetworkConnector { return &twitter.TwitterConnector{} },
	"bluesky":   func() b.NetworkConnector { return &bluesky.BlueskyConnector{} },
	"meta":      func() b.NetworkConnector { return &meta.MetaConnector{} },
}
