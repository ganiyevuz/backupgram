package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"

	"github.com/gotd/td/session"
	"github.com/gotd/td/telegram"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
)

// runDownload fetches a single message by id from a chat and downloads its
// document to --out, printing the resulting local path to stdout.
func runDownload(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("tg-upload download", flag.ContinueOnError)
	chat := fs.String("chat", "", "source chat id (required)")
	msgID := fs.Int("message", 0, "message id of the backup (required)")
	out := fs.String("out", ".", "output directory")
	anySender := fs.Bool("any-sender", false, "accept a file this bot did not send")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *chat == "" || *msgID == 0 {
		return errors.New("download: --chat and --message are required")
	}

	apiID, apiHash, botToken, err := credsFromEnv()
	if err != nil {
		return err
	}
	peer, err := ParseChatID(*chat)
	if err != nil {
		return err
	}

	ctx, cancel := context.WithTimeout(ctx, transferTimeout(maxDownloadSize))
	defer cancel()

	// As in runUpload: client.Run returns nil when the connection ends on its own, so only
	// `finished` means the file is complete, and a session that ends early is followed by
	// a new one, which logs in again only when it has to and fetches the missing parts.
	d := &downloadJob{chat: *chat, peer: peer, msgID: *msgID, out: *out, anySender: *anySender}
	defer d.close()
	storage := new(session.StorageMemory)
	var lastErr error
	for attempt := 1; attempt <= maxSessions; attempt++ {
		finished := false
		client := telegram.NewClient(apiID, apiHash, telegram.Options{SessionStorage: storage})
		runErr := client.Run(ctx, func(ctx context.Context) error {
			if err := ensureBotAuth(ctx, client, botToken); err != nil {
				return fmt.Errorf("bot auth: %w", err)
			}
			if err := d.run(ctx, client); err != nil {
				return err
			}
			finished = true
			return nil
		})
		if finished {
			if err := d.close(); err != nil {
				return fmt.Errorf("close file: %w", err)
			}
			// stdout = the path, for the calling shell to capture.
			fmt.Println(d.dest)
			return nil
		}
		if runErr == nil {
			runErr = errors.New("the connection to Telegram closed before the download finished")
		}
		lastErr = runErr
		if ctx.Err() != nil || !retryableDownloadSession(runErr) {
			return runErr
		}
		left := "the file"
		if d.big != nil {
			left = fmt.Sprintf("%d of %d parts", len(d.big.missing()), d.big.total)
		}
		fmt.Fprintf(os.Stderr, "tg-upload: ⚠️ session %d/%d ended early (%v); reconnecting to fetch %s\n", attempt, maxSessions, runErr, left)
		if err := sleepCtx(ctx, sessionPause); err != nil {
			return lastErr
		}
	}
	return fmt.Errorf("gave up after %d connections: %w", maxSessions, lastErr)
}

// maxDownloadSize is the largest file Telegram holds (Premium: 8000 parts of 512 KB).
const maxDownloadSize = 8000 * bigPartSize

// errRefused marks a message that a new connection would not change: no backup in it, or
// not sent by this bot.
var errRefused = errors.New("refused")

// retryableDownloadSession reports whether a failed session is worth a new connection. An
// expired file reference is: the next session fetches the message, and with it a new one.
func retryableDownloadSession(err error) bool {
	var local *localError
	if errors.Is(err, errRefused) || errors.As(err, &local) {
		return false
	}
	return tgerr.Is(err, "FILE_REFERENCE_EXPIRED") || retryableSession(err)
}

// downloadJob is one file to download; big and file survive a reconnect.
type downloadJob struct {
	chat      string
	peer      tg.InputPeerClass
	msgID     int
	out       string
	anySender bool

	dest string
	file *os.File
	big  *bigDownload
}

func (d *downloadJob) close() error {
	if d.file == nil {
		return nil
	}
	f := d.file
	d.file = nil
	return f.Close()
}

// run checks the message and downloads what is still missing of its file.
func (d *downloadJob) run(ctx context.Context, client *telegram.Client) error {
	self, err := client.Self(ctx)
	if err != nil {
		return fmt.Errorf("bot identity: %w", err)
	}
	api := tg.NewClient(client)

	msgs, err := fetchMessage(ctx, api, d.peer, d.msgID)
	if err != nil {
		return err
	}
	doc, name, err := documentFromMessages(msgs, d.msgID)
	if err != nil {
		return fmt.Errorf("%w: no backup file in message %d of chat %s: %w", errRefused, d.msgID, d.chat, err)
	}
	msg, err := messageByID(msgs, d.msgID)
	if err != nil {
		return fmt.Errorf("%w: %w", errRefused, err)
	}
	if !d.anySender {
		warning, err := checkSender(msg, self.ID)
		if err != nil {
			return fmt.Errorf("message %d %w: %w (--any-sender accepts it)", d.msgID, errRefused, err)
		}
		if warning != "" && d.big == nil {
			fmt.Fprintf(os.Stderr, "tg-upload: ⚠️ message %d: %s\n", d.msgID, warning)
		}
	}

	if d.big == nil {
		d.dest = filepath.Join(d.out, name)
		if d.file, err = os.Create(d.dest); err != nil {
			return &localError{fmt.Errorf("create file: %w", err)}
		}
		d.big = newBigDownload(d.file, name, doc.Size, newProgressLogger())
		fmt.Fprintf(os.Stderr, "tg-upload: ⬇️ downloading %s (message %d)...\n", name, d.msgID)
	} else if doc.Size != d.big.size || name != filepath.Base(d.dest) {
		return fmt.Errorf("%w: message %d now holds another file", errRefused, d.msgID)
	}
	if err := d.big.download(ctx, fileInvoker(ctx, client, api, doc.DCID), doc.AsInputDocumentFileLocation(""), downloadThreads); err != nil {
		return fmt.Errorf("download: %w", err)
	}
	return nil
}

// fetchMessage retrieves a single message by id, choosing the channel or
// plain getMessages call based on the peer type.
func fetchMessage(ctx context.Context, api *tg.Client, peer tg.InputPeerClass, id int) (tg.MessagesMessagesClass, error) {
	ids := []tg.InputMessageClass{&tg.InputMessageID{ID: id}}
	if ch, ok := peer.(*tg.InputPeerChannel); ok {
		return api.ChannelsGetMessages(ctx, &tg.ChannelsGetMessagesRequest{
			Channel: &tg.InputChannel{ChannelID: ch.ChannelID, AccessHash: ch.AccessHash},
			ID:      ids,
		})
	}
	return api.MessagesGetMessages(ctx, ids)
}
