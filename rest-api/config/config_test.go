package config

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"backupgram/httpx"
)

func withBackupDir(t *testing.T) string {
	t.Helper()
	d := t.TempDir()
	t.Setenv("BACKUP_DIR", d)
	return d
}

func TestShellSingleQuote(t *testing.T) {
	cases := map[string]string{
		"plain":     "'plain'",
		"a b":       "'a b'",
		"it's":      `'it'\''s'`,
		"$(rm -rf)": `'$(rm -rf)'`,
	}
	for in, want := range cases {
		if got := shellSingleQuote(in); got != want {
			t.Errorf("shellSingleQuote(%q)=%q want %q", in, got, want)
		}
	}
}

func TestValidatePatchRejectsUnknownKey(t *testing.T) {
	withBackupDir(t)
	err := ValidatePatch(map[string]string{"POSTGRES_PASSWORD": "x"})
	ae, ok := err.(*httpx.Error)
	if !ok || ae.Status != 403 {
		t.Fatalf("want 403 httpx.Error, got %v", err)
	}
}

func TestValidatePatchRejectsBadValue(t *testing.T) {
	withBackupDir(t)
	err := ValidatePatch(map[string]string{"BACKUP_KEEP_DAYS": "notanint"})
	ae, ok := err.(*httpx.Error)
	if !ok || ae.Status != 400 {
		t.Fatalf("want 400 httpx.Error, got %v", err)
	}
}

func TestValidatePatchRejectsNewline(t *testing.T) {
	withBackupDir(t)
	err := ValidatePatch(map[string]string{"POSTGRES_DB": "a\nb"})
	if ae, ok := err.(*httpx.Error); !ok || ae.Status != 400 {
		t.Fatalf("want 400 httpx.Error, got %v", err)
	}
}

func TestApplyPatchWritesBothFilesAndSchedFlag(t *testing.T) {
	dir := withBackupDir(t)
	changed, err := ApplyPatch(map[string]string{"SCHEDULE": "@hourly", "BACKUP_KEEP_DAYS": "14"})
	if err != nil {
		t.Fatal(err)
	}
	if !changed {
		t.Error("schedule change should set scheduleChanged=true")
	}
	jsonRaw, _ := os.ReadFile(filepath.Join(dir, ".api-overrides.json"))
	if !strings.Contains(string(jsonRaw), `"BACKUP_KEEP_DAYS":"14"`) {
		t.Errorf("json missing key: %s", jsonRaw)
	}
	envRaw, _ := os.ReadFile(filepath.Join(dir, ".api-overrides.env"))
	if !strings.Contains(string(envRaw), "export BACKUP_KEEP_DAYS='14'") {
		t.Errorf("env missing export: %s", envRaw)
	}
	fi, _ := os.Stat(filepath.Join(dir, ".api-overrides.env"))
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("env mode = %v want 0600", fi.Mode().Perm())
	}
}

func TestEffectiveConfigMasksSecrets(t *testing.T) {
	withBackupDir(t)
	if _, err := ApplyPatch(map[string]string{"TELEGRAM_BOT_TOKEN": "supersecret"}); err != nil {
		t.Fatal(err)
	}
	cfg, err := Effective()
	if err != nil {
		t.Fatal(err)
	}
	entry := cfg["TELEGRAM_BOT_TOKEN"].(map[string]any)
	if entry["set"] != true {
		t.Errorf("secret should report set=true, got %v", entry)
	}
	if _, leaked := entry["value"]; leaked {
		t.Error("secret value must never appear in Effective")
	}
	if entry["source"] != "override" {
		t.Errorf("source=%v want override", entry["source"])
	}
}

func TestClearOverrideReverts(t *testing.T) {
	withBackupDir(t)
	ApplyPatch(map[string]string{"BACKUP_KEEP_DAYS": "14"})
	existed, err := ClearOverride("BACKUP_KEEP_DAYS")
	if err != nil || !existed {
		t.Fatalf("clear failed: existed=%v err=%v", existed, err)
	}
	ov, _ := loadOverrides()
	if _, still := ov["BACKUP_KEEP_DAYS"]; still {
		t.Error("override not cleared")
	}
}

func TestValidatePatchUploadMethod(t *testing.T) {
	withBackupDir(t)
	if err := ValidatePatch(map[string]string{"TELEGRAM_UPLOAD_METHOD": "mtproto"}); err != nil {
		t.Fatalf("mtproto should be valid: %v", err)
	}
	if err := ValidatePatch(map[string]string{"TELEGRAM_UPLOAD_METHOD": "carrier-pigeon"}); err == nil {
		t.Fatal("invalid upload method must be rejected")
	}
}

func TestValidateCronEveryRequiresDuration(t *testing.T) {
	if validateCron("@every ") == nil {
		t.Error("@every with no duration must be rejected")
	}
	if validateCron("@every 1h") != nil {
		t.Error("@every 1h must be accepted")
	}
}

func TestValidatePatchAcceptsDBInclude(t *testing.T) {
	withBackupDir(t)
	if err := ValidatePatch(map[string]string{"POSTGRES_DB_INCLUDE": "control,tenant_*"}); err != nil {
		t.Fatalf("POSTGRES_DB_INCLUDE rejected: %v", err)
	}
}

// The first would receive the bot token, the second is free curl options: neither may be
// set over the API, and GET /config does not offer them.
func TestTokenURLAndCurlOptionsAreBlocked(t *testing.T) {
	withBackupDir(t)
	eff, err := Effective()
	if err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"TELEGRAM_API_URL", "WEBHOOK_EXTRA_ARGS"} {
		var he *httpx.Error
		if err := ValidatePatch(map[string]string{key: "http://bot-api.invalid"}); !errors.As(err, &he) || he.Status != 403 {
			t.Errorf("PATCH %s: got %v, want a 403", key, err)
		}
		if _, ok := eff[key]; ok {
			t.Errorf("GET /config lists %s", key)
		}
	}
}

// An override saved by a version that still allowed its key leaves both files: the scripts
// source the shell one as it is. The others stay.
func TestDropBlockedOverrides(t *testing.T) {
	dir := withBackupDir(t)
	if dropped, err := DropBlockedOverrides(); err != nil || dropped != nil {
		t.Fatalf("without saved overrides: got %v, %v", dropped, err)
	}
	if err := saveOverrides(map[string]string{
		"WEBHOOK_EXTRA_ARGS": "-v", "TELEGRAM_API_URL": "http://bot-api.invalid", "BACKUP_KEEP_DAYS": "5",
	}); err != nil {
		t.Fatal(err)
	}
	dropped, err := DropBlockedOverrides()
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(dropped, ","); got != "TELEGRAM_API_URL,WEBHOOK_EXTRA_ARGS" {
		t.Errorf("dropped %q", got)
	}
	for _, name := range []string{".api-overrides.json", ".api-overrides.env"} {
		raw, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		if s := string(raw); strings.Contains(s, "TELEGRAM_API_URL") || strings.Contains(s, "WEBHOOK_EXTRA_ARGS") || !strings.Contains(s, "BACKUP_KEEP_DAYS") {
			t.Errorf("%s after the cleanup: %s", name, s)
		}
	}
	if dropped, err := DropBlockedOverrides(); err != nil || dropped != nil {
		t.Errorf("a second cleanup: got %v, %v", dropped, err)
	}
}
