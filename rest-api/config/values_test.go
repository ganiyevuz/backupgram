package config

import (
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"backupgram/httpx"
)

func TestValidatePatchAcceptsSafeValues(t *testing.T) {
	for key, values := range map[string][]string{
		"POSTGRES_EXTRA_OPTS": {
			"", "-Z1", "-Z0 -Fd", "-Fc", "-F c -Z 5", "--format custom", "-j4 -Fd", "-nfoo", "-E UTF8", "-n схема",
			"--format=custom --compress=zstd:level=3,long", "-n public -t s.*  -O -x", "--section=pre-data",
			"-Fc --enable-row-security --lock-wait-timeout=60s --exclude-schema=b*_before_*",
		},
		"TELEGRAM_CHAT_ID":   {"", "1", "-100123,456", "1, 2", "@my_channel"},
		"TELEGRAM_THREAD_ID": {"", "42"},
		"POSTGRES_DB":        {"", "a,b", "my-db.x a"},
	} {
		for _, value := range values {
			if err := ValidatePatch(map[string]string{key: value}); err != nil {
				t.Errorf("%s=%q refused: %v", key, value, err)
			}
		}
	}
}

// These settings reach a command line of the backup scripts: nothing in them may pick
// another server, name a file or start a new option.
func TestValidatePatchRefusesUnsafeValues(t *testing.T) {
	for key, values := range map[string][]string{
		"POSTGRES_EXTRA_OPTS": {
			// connection, files, other servers
			"-h h", "-hx", "--host=h", "-p1", "-U u", "-d x", "--dbname=x", "-l x", "-W", "--role=r",
			"-f x", "--file=x", "--filter=x", "--include-foreign-data=x", "--snapshot=x",
			// abbreviated, combined, bare words, a flag with a value
			"--fil=x", "-Ox", "x", "-", "--", "--no-owner=x",
			// missing or bad values, an option in place of a value
			"-n", "--schema", "--schema=", "-n --file=x", "-n -fx", "-Fx", "-Z x;y",
			// pg_dumpall reads -t as a switch, and the rest as more options
			"-thx", "-tfx", "-tUx", "-tpublic",
			// quotes, and a blank that only Go would split at
			`-n "a`, `-n a\`, "-n `x`", "-O\u00a0--file=x", "-Fc\tx",
			// control characters: other tools split at them
			"-Fd -n a\v--file=x", "-Fd -n a\f--file=x", "-n a\x01b",
		},
		"TELEGRAM_CHAT_ID":   {"<x", "@/x", "@", "1;2", "1,<x", "a"},
		"TELEGRAM_THREAD_ID": {"<x", "-1", "1 2"},
		"POSTGRES_DB":        {"dbname=x", "a/b", "postgres://h", "a:b"},
	} {
		for _, value := range values {
			var he *httpx.Error
			if err := ValidatePatch(map[string]string{key: value}); !errors.As(err, &he) || he.Status != 400 {
				t.Errorf("%s=%q: got %v, want a 400", key, value, err)
			}
		}
	}
}

// A saved value that would be refused today is reported and not used.
func TestInvalidOverridesAreIgnored(t *testing.T) {
	withBackupDir(t)
	if err := saveOverrides(map[string]string{"POSTGRES_EXTRA_OPTS": "--role=x", "BACKUP_KEEP_DAYS": "5"}); err != nil {
		t.Fatal(err)
	}
	_, bad, err := SavedOverrides()
	if err != nil || len(bad) != 1 || bad[0] != "POSTGRES_EXTRA_OPTS" {
		t.Errorf("got %v, %v; want only POSTGRES_EXTRA_OPTS", bad, err)
	}
	if got := Get("POSTGRES_EXTRA_OPTS"); got != "" {
		t.Errorf("the refused value is in use: %q", got)
	}
}

// What the scripts read: only what a PATCH would accept, whatever the file holds.
func TestWriteOverrides(t *testing.T) {
	dir := withBackupDir(t)
	write := func(content string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, ".api-overrides.json"), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	var out strings.Builder
	if ignored, err := WriteOverrides(&out); err != nil || ignored != nil || out.String() != "" {
		t.Errorf("without a file: %q, %v, %v", out.String(), ignored, err)
	}

	write(`{"POSTGRES_DB":"it's $(id),my shop","BACKUP_KEEP_DAYS":"14","POSTGRES_DB_EXCLUDE":"",
		"BACKUP_KEEP_WEEKS":"a[$(id)]","POSTGRES_EXTRA_OPTS":"-f /x","PATH":"/evil",
		"POSTGRES_DB_INCLUDE":"a\u0000PATH"}`)
	ignored, err := WriteOverrides(&out)
	if err != nil {
		t.Fatal(err)
	}
	want := "BACKUP_KEEP_DAYS\x0014\x00POSTGRES_DB\x00it's $(id),my shop\x00POSTGRES_DB_EXCLUDE\x00\x00"
	if out.String() != want {
		t.Errorf("got %q\nwant %q", out.String(), want)
	}
	if got := strings.Join(ignored, " "); got != "BACKUP_KEEP_WEEKS PATH POSTGRES_DB_INCLUDE POSTGRES_EXTRA_OPTS" {
		t.Errorf("ignored %q", got)
	}

	out.Reset()
	write("{bad")
	if _, err := WriteOverrides(&out); err == nil || out.String() != "" {
		t.Errorf("a damaged file: %q, %v; want an error and no output", out.String(), err)
	}
}

// GET /config shows the value in use, not a saved one that is ignored.
func TestEffectiveSkipsIgnoredOverrides(t *testing.T) {
	withBackupDir(t)
	t.Setenv("POSTGRES_EXTRA_OPTS", "-Z1")
	if err := saveOverrides(map[string]string{"POSTGRES_EXTRA_OPTS": "--role=x", "BACKUP_KEEP_DAYS": "5"}); err != nil {
		t.Fatal(err)
	}
	got, err := Effective()
	if err != nil {
		t.Fatal(err)
	}
	for key, want := range map[string]map[string]any{
		"POSTGRES_EXTRA_OPTS": {"value": "-Z1", "source": "base"},
		"BACKUP_KEEP_DAYS":    {"value": "5", "source": "override"},
	} {
		if !reflect.DeepEqual(got[key], want) {
			t.Errorf("%s: got %v, want %v", key, got[key], want)
		}
	}
}
