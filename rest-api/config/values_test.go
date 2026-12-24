package config

import (
	"errors"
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

// A saved value that would be refused today is reported and left alone.
func TestInvalidOverridesAreKept(t *testing.T) {
	withBackupDir(t)
	if err := saveOverrides(map[string]string{"POSTGRES_EXTRA_OPTS": "--role=x", "BACKUP_KEEP_DAYS": "5"}); err != nil {
		t.Fatal(err)
	}
	bad, err := InvalidOverrides()
	if err != nil || len(bad) != 1 || bad[0] != "POSTGRES_EXTRA_OPTS" {
		t.Errorf("got %v, %v; want only POSTGRES_EXTRA_OPTS", bad, err)
	}
	if got := Get("POSTGRES_EXTRA_OPTS"); got != "--role=x" {
		t.Errorf("the saved value became %q", got)
	}
}
