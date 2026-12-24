package config

import (
	"fmt"
	"io"
	"regexp"
	"strings"
)

// Values an API caller may set for the settings that end up on a command line of the
// backup scripts. Each check also accepts "" (the setting is off). The container's own
// environment is not checked: whoever sets that already controls the container.

var (
	chatIDRe     = regexp.MustCompile(`^(-?[0-9]+|@[A-Za-z][A-Za-z0-9_]*)$`)
	digitsRe     = regexp.MustCompile(`^[0-9]+$`)
	compressRe   = regexp.MustCompile(`^([0-9]|none|(gzip|lz4|zstd)(:[a-z0-9=,]+)?)$`)
	formatRe     = regexp.MustCompile(`^(c|custom|d|directory|p|plain|t|tar)$`)
	lockTimeout  = regexp.MustCompile(`^[0-9]+(us|ms|s|min|h|d)?$`)
	sectionRe    = regexp.MustCompile(`^(pre-data|data|post-data)$`)
	identifierRe = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]*$`)
	// An object name pattern. No quotes or backslashes: the scripts split at blanks and
	// never interpret them, so a quoted name would not mean what it looks like.
	patternRe = regexp.MustCompile(`^[^-'"\\` + "`" + `][^'"\\` + "`" + `]*$`)
)

// dumpFlags are the pg_dump / pg_dumpall options without a value.
var dumpFlags = setOf(`
	-a --data-only -b --large-objects --blobs -B --no-large-objects --no-blobs
	-c --clean -C --create -g --globals-only -O --no-owner -r --roles-only
	-s --schema-only -v --verbose -x --no-privileges --no-acl
	--attribute-inserts --column-inserts --disable-dollar-quoting --disable-triggers
	--enable-row-security --if-exists --inserts --load-via-partition-root --no-comments
	--no-data --no-policies --no-publications --no-role-passwords --no-schema
	--no-security-labels --no-statistics --no-subscriptions --no-sync
	--no-table-access-method --no-tablespaces --no-toast-compression
	--no-unlogged-table-data --on-conflict-do-nothing --quote-all-identifiers
	--sequence-data --serializable-deferrable --statistics --statistics-only
	--strict-names --use-set-session-authorization`)

// dumpOptions are those with a value, and what it may be. Left out on purpose: the
// connection (-h -p -U -d --role …), files (-f --filter) and --include-foreign-data, which
// connects to other servers.
var dumpOptions = map[string]*regexp.Regexp{
	"-F": formatRe, "--format": formatRe,
	"-Z": compressRe, "--compress": compressRe,
	"-j": digitsRe, "--jobs": digitsRe,
	"-n": patternRe, "--schema": patternRe,
	"-N": patternRe, "--exclude-schema": patternRe,
	"-t": patternRe, "--table": patternRe,
	"-T": patternRe, "--exclude-table": patternRe,
	"-e": patternRe, "--extension": patternRe,
	"-E": identifierRe, "--encoding": identifierRe,
	"-S": identifierRe, "--superuser": identifierRe,
	"--exclude-database":                patternRe,
	"--exclude-extension":               patternRe,
	"--exclude-table-and-children":      patternRe,
	"--exclude-table-data":              patternRe,
	"--exclude-table-data-and-children": patternRe,
	"--table-and-children":              patternRe,
	"--extra-float-digits":              digitsRe,
	"--lock-wait-timeout":               lockTimeout,
	"--rows-per-insert":                 digitsRe,
	"--section":                         sectionRe,
}

func setOf(words string) map[string]bool {
	m := map[string]bool{}
	for _, w := range strings.Fields(words) {
		m[w] = true
	}
	return m
}

// shellWords splits like the scripts' unquoted expansion does: at spaces and tabs only (a
// newline is refused for every key).
func shellWords(s string) []string {
	return strings.FieldsFunc(s, func(r rune) bool { return r == ' ' || r == '\t' })
}

// listItems splits a list setting: commas and blanks both separate.
func listItems(s string) []string {
	return shellWords(strings.ReplaceAll(s, ",", " "))
}

func validateChatIDs(s string) error {
	for _, id := range listItems(s) {
		if !chatIDRe.MatchString(id) {
			return fmt.Errorf("must be numeric chat ids or @channel names, separated by commas")
		}
	}
	return nil
}

func validateThreadID(s string) error {
	if s != "" && !digitsRe.MatchString(s) {
		return fmt.Errorf("must be a number, or empty")
	}
	return nil
}

func validateDBNames(s string) error {
	if strings.ContainsAny(s, "/=:") {
		return fmt.Errorf("a database name set over the API cannot contain / = or :")
	}
	return nil
}

// validateDumpOpts accepts only options from the two lists above, spelled in full or as a
// single short option (-Fc, -F c, --format=c, --format c).
func validateDumpOpts(s string) error {
	words := shellWords(s)
	for i := 0; i < len(words); i++ {
		word := words[i]
		if dumpFlags[word] {
			continue
		}
		name, value, attached := word, "", false
		if strings.HasPrefix(word, "--") {
			name, value, attached = strings.Cut(word, "=")
		} else if strings.HasPrefix(word, "-t") && len(word) > 2 {
			// pg_dumpall (cluster mode) reads -t as a switch, so it would take the rest of
			// the word as more options: -thx is -t -h x, another server.
			return fmt.Errorf("write -t with a space before its value, or --table=")
		} else if len(word) > 2 {
			name, value, attached = word[:2], word[2:], true
		}
		allowed, ok := dumpOptions[name]
		if !ok {
			return fmt.Errorf("option %q cannot be set over the API; set it in the container's environment", name)
		}
		if !attached {
			if i++; i == len(words) {
				return fmt.Errorf("option %s needs a value", name)
			}
			value = words[i]
		}
		if !allowed.MatchString(value) {
			return fmt.Errorf("option %s cannot take the value %q over the API", name, value)
		}
	}
	return nil
}

// SavedOverrides splits the saved overrides into those the API would accept today, which
// are in use, and the sorted names of the others, which are ignored. The file lies in the
// backup folder, where others may be able to write, so its content is checked like a request.
func SavedOverrides() (valid map[string]string, ignored []string, err error) {
	cur, err := loadOverrides()
	if err != nil {
		return nil, nil, err
	}
	valid = map[string]string{}
	for _, k := range sortedKeys(cur) {
		if checkOverride(k, cur[k]) != nil {
			ignored = append(ignored, k)
			continue
		}
		valid[k] = cur[k]
	}
	return valid, ignored, nil
}

// WriteOverrides prints the saved overrides in use as KEY NUL VALUE NUL, for the scripts
// (scripts/lib/overrides.sh). No value holds a NUL: control characters are refused.
func WriteOverrides(w io.Writer) (ignored []string, err error) {
	valid, ignored, err := SavedOverrides()
	if err != nil {
		return nil, err
	}
	var b strings.Builder
	for _, k := range sortedKeys(valid) {
		b.WriteString(k + "\x00" + valid[k] + "\x00")
	}
	_, err = io.WriteString(w, b.String())
	return ignored, err
}
