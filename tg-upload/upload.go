package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"github.com/gotd/td/crypto"
	"github.com/gotd/td/session"
	"github.com/gotd/td/telegram"
	"github.com/gotd/td/telegram/message"
	"github.com/gotd/td/telegram/message/styling"
	"github.com/gotd/td/telegram/uploader"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
)

// runUpload implements the default (no-subcommand) behaviour: upload a file and
// fan it out to one or more chats. args is os.Args[1:] (no subcommand consumed).
func runUpload(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("tg-upload", flag.ContinueOnError)
	file := fs.String("file", "", "path to the file to upload (required)")
	chat := fs.String("chat", "", "target chat id (required)")
	thread := fs.Int("thread", 0, "message thread / forum topic id (0 = none)")
	caption := fs.String("caption", "", "document caption")
	printIDs := fs.Bool("print-ids", false, `print "<chat> <message id>" on stdout for every chat that received the file`)
	if err := fs.Parse(args); err != nil {
		return err
	}

	if *file == "" || *chat == "" {
		return errors.New("--file and --chat are required")
	}

	apiID, apiHash, botToken, err := credsFromEnv()
	if err != nil {
		return err
	}

	targets, err := splitChats(*chat)
	if err != nil {
		return err
	}

	f, err := os.Open(*file)
	if err != nil {
		return fmt.Errorf("open file: %w", err)
	}
	defer f.Close()
	stat, err := f.Stat()
	if err != nil {
		return fmt.Errorf("stat file: %w", err)
	}

	ctx, cancel := context.WithTimeout(ctx, transferTimeout(stat.Size()))
	defer cancel()

	baseName := filepath.Base(*file)
	progress := newProgressLogger()
	var big *bigUpload
	if stat.Size() > bigFileThreshold {
		id, err := crypto.RandInt64(crypto.DefaultRand())
		if err != nil {
			return fmt.Errorf("file id: %w", err)
		}
		big = newBigUpload(f, baseName, stat.Size(), id, progress)
	}

	// One connection per session. gotd's client.Run returns nil when the connection
	// ends on its own (it treats context.Canceled as a clean stop), even if the upload
	// was still running: without the `finished` check below that reported a partial
	// upload as a success (exit 0, nothing sent). A session that ends early is retried
	// with a new connection; a big file then resumes from the parts Telegram confirmed.
	// The session (auth key and login) lives in memory for the whole run and is shared
	// by every connection, so a reconnect does not log the bot in again: Telegram
	// limits bot logins and answers too many with FLOOD_WAIT on the login itself.
	storage := new(session.StorageMemory)
	var inputFile tg.InputFileClass
	var lastErr error
	for attempt := 1; attempt <= maxSessions; attempt++ {
		finished, sendErr := false, error(nil)
		client := telegram.NewClient(apiID, apiHash, telegram.Options{SessionStorage: storage})
		runErr := client.Run(ctx, func(ctx context.Context) error {
			if err := ensureBotAuth(ctx, client, botToken); err != nil {
				return fmt.Errorf("bot auth: %w", err)
			}
			api := tg.NewClient(client)

			if inputFile == nil {
				var err error
				if big != nil {
					inputFile, err = big.upload(ctx, newRetryClient(api), 4)
				} else {
					// the small-file uploader reads f from its current offset: rewind for a retry
					if _, err = f.Seek(0, io.SeekStart); err != nil {
						return fmt.Errorf("rewind file: %w", err)
					}
					inputFile, err = uploader.NewUploader(newRetryClient(api)).
						WithThreads(4).
						WithPartSize(bigPartSize).
						WithProgress(progress).
						Upload(ctx, uploader.NewUpload(baseName, f, stat.Size()))
				}
				if err != nil {
					inputFile = nil
					return fmt.Errorf("upload: %w", err)
				}
			}
			// finished only once the send itself returned: a session that ends while
			// the message is being sent is retried too (the uploaded file is reused).
			sendErr = sendToTargets(ctx, api, inputFile, baseName, *caption, *thread, targets, *printIDs)
			finished = true
			return sendErr
		})
		if finished {
			return sendErr
		}
		if runErr == nil {
			runErr = errors.New("the connection to Telegram closed before the upload finished")
		}
		lastErr = runErr
		if ctx.Err() != nil || !retryableSession(runErr) {
			return runErr
		}
		left := "the file"
		if big != nil {
			left = fmt.Sprintf("%d of %d parts", big.remaining(), big.total)
		}
		fmt.Fprintf(os.Stderr, "tg-upload: ⚠️ session %d/%d ended early (%v); reconnecting to send the remaining %s\n", attempt, maxSessions, runErr, left)
		if err := sleepCtx(ctx, sessionPause); err != nil {
			return lastErr
		}
	}
	return fmt.Errorf("gave up after %d connections: %w", maxSessions, lastErr)
}

const (
	maxSessions  = 6               // connections per upload, the first included
	sessionPause = 3 * time.Second // pause before reconnecting
)

// maxLoginWait is the longest FLOOD_WAIT on the bot login that is waited out; a longer
// one ends the upload (the backup stays saved locally).
const maxLoginWait = 20 * time.Minute

// ensureBotAuth logs the bot in unless the shared session already is, waiting out a
// FLOOD_WAIT on the login of up to maxLoginWait.
func ensureBotAuth(ctx context.Context, client *telegram.Client, botToken string) error {
	if status, err := client.Auth().Status(ctx); err == nil && status.Authorized {
		return nil
	}
	for {
		_, err := client.Auth().Bot(ctx, botToken)
		if err == nil {
			return nil
		}
		wait, isFlood := tgerr.AsFloodWait(err)
		if !isFlood || wait > maxLoginWait {
			return err
		}
		fmt.Fprintf(os.Stderr, "tg-upload: ⏳ Telegram asks to wait %s before the bot logs in again (FLOOD_WAIT); waiting\n", wait)
		if err := sleepCtx(ctx, wait+time.Second); err != nil {
			return err
		}
	}
}

// retryableSession reports whether a session that ended before the file was sent is
// worth a new connection: anything but a Telegram error below 500 (a bad request, an
// invalid bot token, a missing permission), which another try cannot fix.
func retryableSession(err error) bool {
	if rpcErr, ok := tgerr.As(err); ok {
		return rpcErr.Code >= 500 || rpcErr.Code == 420
	}
	return true
}

// sendToTargets sends the uploaded file to every chat and embeds each message's
// restore id in its caption. With printIDs it prints "<chat> <message id>" on
// stdout for each chat that received it (backup.sh collects the ids of a split
// backup's parts). It fails only when no chat received the file.
func sendToTargets(ctx context.Context, api *tg.Client, inputFile tg.InputFileClass, baseName, caption string, thread int, targets []chatTarget, printIDs bool) error {
	var docOpts []message.StyledTextOption
	if caption != "" {
		docOpts = append(docOpts, styling.Plain(caption))
	}

	sender := message.NewSender(api)
	useThread := thread != 0 && len(targets) == 1

	sent := 0
	for _, t := range targets {
		rb := sender.To(t.peer)
		var b *message.Builder
		if useThread {
			b = rb.Reply(thread)
		} else {
			b = rb.CloneBuilder()
		}
		doc := message.UploadedDocument(inputFile, docOpts...).
			Filename(baseName).
			ForceFile(true)
		upd, err := b.Media(ctx, doc)
		if err != nil {
			fmt.Fprintf(os.Stderr, "tg-upload: ⚠️ failed to send to %s: %v\n", t.raw, err)
			continue
		}
		sent++
		fmt.Fprintf(os.Stderr, "tg-upload: ✅ sent to %s\n", t.raw)
		if id := editCaptionAfterSend(ctx, api, t.peer, upd, caption); printIDs && id != 0 {
			fmt.Printf("%s %d\n", t.raw, id)
		}
	}
	if sent == 0 {
		return fmt.Errorf("upload succeeded but all %d send(s) failed", len(targets))
	}
	return nil
}

// defaultAPIID and defaultAPIHash are the shared fallback Telegram app
// credentials, compiled in via -ldflags "-X main.defaultAPIID=... -X
// main.defaultAPIHash=...". They are empty unless the image was built with the
// tg_default_api build secret. They only identify the *app* to Telegram; the
// bot token still authenticates and operator data is never exposed.
var (
	defaultAPIID   string
	defaultAPIHash string
)

// credsFromEnv reads and validates the Telegram MTProto credentials, falling
// back to the compiled-in shared defaults when the operator set neither
// TELEGRAM_API_ID nor TELEGRAM_API_HASH.
func credsFromEnv() (apiID int, apiHash, botToken string, err error) {
	rawAPIID := os.Getenv("TELEGRAM_API_ID")
	apiHash = os.Getenv("TELEGRAM_API_HASH")
	if rawAPIID == "" && apiHash == "" && defaultAPIID != "" && defaultAPIHash != "" {
		rawAPIID = defaultAPIID
		apiHash = defaultAPIHash
		fmt.Fprintln(os.Stderr, "tg-upload: ℹ️ using backupgram's shared Telegram app; set your own TELEGRAM_API_ID/TELEGRAM_API_HASH (https://my.telegram.org/apps) to be fully independent.")
	}
	if rawAPIID == "" {
		return 0, "", "", errors.New("TELEGRAM_API_ID must be set")
	}
	apiID, err = strconv.Atoi(rawAPIID)
	if err != nil {
		return 0, "", "", fmt.Errorf("invalid TELEGRAM_API_ID %q: %w", rawAPIID, err)
	}
	botToken = os.Getenv("TELEGRAM_BOT_TOKEN")
	if apiHash == "" || botToken == "" {
		return 0, "", "", errors.New("TELEGRAM_API_HASH and TELEGRAM_BOT_TOKEN must be set")
	}
	return apiID, apiHash, botToken, nil
}
