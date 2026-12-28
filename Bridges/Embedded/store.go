package main

import (
	"encoding/hex"
	"errors"
	"net/url"
	"os"
	"path/filepath"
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
