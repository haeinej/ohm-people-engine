package main

import (
	"context"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"sync"
	"syscall"

	sqlite "github.com/ncruces/go-sqlite3"
	"github.com/ncruces/go-sqlite3/driver"
	_ "github.com/ncruces/go-sqlite3/vfs/adiantum"
	"go.mau.fi/util/dbutil"
)

// One companion per local Mac profile. Keep the lock until after bridge shutdown.
func lockStore(dir string) (*os.File, error) {
	if !filepath.IsAbs(dir) {
		return nil, errors.New("invalid session directory")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return nil, errors.New("unsafe session directory")
	}
	f, err := os.OpenFile(filepath.Join(dir, "session.lock"), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	if err = syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}

func openStore(path string, secret []byte) (*dbutil.Database, error) {
	uri := ":memory:"
	if path != "" {
		if len(secret) != 32 {
			return nil, errors.New("missing key")
		}
		uri = (&url.URL{Scheme: "file", Path: path, RawQuery: "vfs=adiantum"}).String()
	}
	raw, err := driver.Open(uri, func(conn *sqlite.Conn) error {
		if path != "" {
			if err := conn.Exec("PRAGMA hexkey='" + hex.EncodeToString(secret) + "'"); err != nil {
				return err
			}
		}
		return conn.Exec("PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON; PRAGMA temp_store=MEMORY; PRAGMA busy_timeout=5000;")
	})
	if err != nil {
		return nil, err
	}
	raw.SetMaxOpenConns(1)
	db, err := dbutil.NewWithDB(raw, "sqlite3")
	if err != nil {
		raw.Close()
		return nil, err
	}
	if _, err = raw.Exec("SELECT count(*) FROM sqlite_master"); err != nil {
		raw.Close()
		return nil, err
	}
	return db, nil
}

// Only the latest visible state is cached. A deletion replaces its former
// contents, and a cleared or locked chat drops the whole transcript.
type cache struct {
	timers  map[string]uint32
	mu      sync.Mutex
	db      *sql.DB
	aliases map[string]string
	blocked map[string]bool
	allowed map[string]bool
	emit    func(update)
}

func newCache(db *sql.DB, emit func(update)) (*cache, error) {
	_, err := db.Exec(`CREATE TABLE IF NOT EXISTS ohm_chat (id TEXT PRIMARY KEY, value BLOB NOT NULL);
 CREATE TABLE IF NOT EXISTS ohm_directory (id TEXT PRIMARY KEY, name TEXT, phone TEXT);`)
	if err != nil {
		return nil, err
	}
	return &cache{timers: map[string]uint32{}, db: db, aliases: make(map[string]string), blocked: make(map[string]bool), allowed: make(map[string]bool), emit: emit}, nil
}

func (c *cache) register(row *chatDelta) {
	if row.Timer != nil {
		c.timers[row.ID] = *row.Timer
	}
	c.allowed[row.ID] = !row.Locked && !row.Clear
	if row.Locked {
		c.blocked[row.ID] = true
	}
}

func (c *cache) target(id string) (uint32, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.blocked[id] {
		return 0, false
	}
	timer := c.timers[id]
	found := c.allowed[id]
	for lid, pn := range c.aliases {
		if id == lid || id == pn {
			if c.blocked[lid] || c.blocked[pn] {
				return 0, false
			}
			timer = max(timer, c.timers[lid], c.timers[pn])
			found = found || c.allowed[lid] || c.allowed[pn]
		}
	}
	return timer, found
}

func (c *cache) replay(ctx context.Context) error {
	d := newDirectory()
	rows, err := c.db.QueryContext(ctx, "SELECT id,coalesce(name,''),coalesce(phone,'') FROM ohm_directory")
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var id, name, phone string
		if err = rows.Scan(&id, &name, &phone); err != nil {
			return err
		}
		d.add(id, name)
		d.pair(phone, id)
	}
	if err = rows.Err(); err != nil {
		return err
	}
	c.aliases = d.Aliases
	c.emit(update{Kind: "directory", Directory: d})
	chats, err := c.db.QueryContext(ctx, "SELECT value FROM ohm_chat")
	if err != nil {
		return err
	}
	defer chats.Close()
	for chats.Next() {
		var data []byte
		var row chatDelta
		if err = chats.Scan(&data); err != nil {
			return err
		}
		if err = json.Unmarshal(data, &row); err != nil {
			return err
		}
		c.register(&row)
		c.emit(update{Kind: "chat", Chat: &row})
	}
	return chats.Err()
}

func (c *cache) record(u update) {
	c.mu.Lock()
	defer c.mu.Unlock()
	var err error
	if d := u.Directory; d != nil {
		for lid, pn := range d.Aliases {
			c.aliases[lid] = pn
		}
		err = c.saveNames(d)
	} else if row := u.Chat; row != nil {
		if c.blocked[row.ID] {
			return
		}
		c.register(row)
		err = c.saveChat(*row)
	}
	c.emit(u)
	if err != nil {
		c.emit(update{Kind: "cache_error"})
	}
}

func (c *cache) saveNames(d *directory) error {
	tx, err := c.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for id, name := range d.Names {
		if _, err = tx.Exec("INSERT INTO ohm_directory(id,name) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name", id, name); err != nil {
			return err
		}
	}
	for id, pn := range d.Aliases {
		if _, err = tx.Exec("INSERT INTO ohm_directory(id,phone) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET phone=excluded.phone", id, pn); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (c *cache) saveChat(row chatDelta) error {
	var data []byte
	err := c.db.QueryRow("SELECT value FROM ohm_chat WHERE id=?", row.ID).Scan(&data)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	if row.Locked || row.Clear {
		row.Messages = nil
		row.Title = ""
	} else if len(data) > 0 {
		var old chatDelta
		if err = json.Unmarshal(data, &old); err != nil {
			return err
		}
		if old.Clear {
			row.Cleared = old.Time
		} else {
			row.Cleared = old.Cleared
		}
		if row.Timer == nil {
			row.Timer = old.Timer
		}
		if row.Title == "" {
			row.Title = old.Title
		}
		row.Time = max(row.Time, old.Time)
		items := make(map[string]line, len(old.Messages))
		for _, m := range old.Messages {
			items[m.ID] = m
		}
		for _, m := range row.Messages {
			if prev, ok := items[m.ID]; ok {
				if prev.Delete || (!m.Edited && !m.Delete) {
					continue
				}
				if m.Edited {
					m.Time = prev.Time
				}
			}
			if m.Delete || m.Time > row.Cleared {
				items[m.ID] = m
			}
		}
		row.Messages = nil
		for _, m := range items {
			row.Messages = append(row.Messages, m)
		}
	}
	data, err = json.Marshal(row)
	if err != nil {
		return err
	}
	_, err = c.db.Exec("INSERT OR REPLACE INTO ohm_chat(id,value) VALUES (?,?)", row.ID, data)
	return err
}
