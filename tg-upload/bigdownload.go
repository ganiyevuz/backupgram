package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"sync"

	"github.com/gotd/td/tdsync"
	"github.com/gotd/td/telegram/uploader"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
)

// downloadThreads is the number of parts in flight. Measured through the file servers
// (Client.FileDC): 4 and 8 are equally fast, and with 16 Telegram closes the connections.
const downloadThreads = 4

// fileClient is the one call a download needs, so that tests can stand in for Telegram.
type fileClient interface {
	UploadGetFile(ctx context.Context, req *tg.UploadGetFileRequest) (tg.UploadFileClass, error)
}

// bigDownload downloads a file of a known size in 512 KB parts and remembers which parts
// are written, so that a new connection to Telegram carries on with the missing ones
// instead of starting over (what bigUpload does for uploads).
type bigDownload struct {
	w     io.WriterAt
	name  string
	size  int64
	total int

	mu       sync.Mutex
	done     []bool
	written  int64
	progress uploader.Progress
}

func newBigDownload(w io.WriterAt, name string, size int64, progress uploader.Progress) *bigDownload {
	total := int((size + bigPartSize - 1) / bigPartSize)
	return &bigDownload{w: w, name: name, size: size, total: total, done: make([]bool, total), progress: progress}
}

// missing lists the parts that are not written yet.
func (b *bigDownload) missing() []int {
	b.mu.Lock()
	defer b.mu.Unlock()
	var parts []int
	for i, d := range b.done {
		if !d {
			parts = append(parts, i)
		}
	}
	return parts
}

// download fetches every part not written yet, with `threads` parts in flight.
func (b *bigDownload) download(ctx context.Context, rpc fileClient, loc tg.InputFileLocationClass, threads int) error {
	g := tdsync.NewCancellableGroup(ctx)
	missing := b.missing()
	parts := make(chan int, len(missing))
	for _, i := range missing {
		parts <- i
	}
	close(parts)
	for w := 0; w < threads; w++ {
		g.Go(func(ctx context.Context) error {
			for i := range parts {
				if err := b.getPart(ctx, rpc, loc, i); err != nil {
					return err
				}
			}
			return nil
		})
	}
	return g.Wait()
}

func (b *bigDownload) getPart(ctx context.Context, rpc fileClient, loc tg.InputFileLocationClass, i int) error {
	offset := int64(i) * bigPartSize
	// Precise lifts the rule that a part may not cross a 1 MB boundary; Limit stays the
	// full part size for the last part too (Telegram returns what is left).
	req := &tg.UploadGetFileRequest{Precise: true, Location: loc, Offset: offset, Limit: bigPartSize}
	res, err := retryPart(ctx, i, partAttempts, sleepCtx, retryableDownload, func() (tg.UploadFileClass, error) {
		for {
			res, err := rpc.UploadGetFile(ctx, req)
			if flood, ferr := tgerr.FloodWait(ctx, err); ferr != nil {
				if flood {
					continue // FloodWait already slept the time Telegram asked for
				}
				return nil, ferr
			}
			return res, nil
		}
	})
	if err != nil {
		return fmt.Errorf("download part %d: %w", i, err)
	}
	file, ok := res.(*tg.UploadFile)
	if !ok {
		return fmt.Errorf("download part %d: unexpected answer %T", i, res)
	}
	if want := min(bigPartSize, b.size-offset); int64(len(file.Bytes)) != want {
		return fmt.Errorf("download part %d: got %d bytes, expected %d", i, len(file.Bytes), want)
	}
	if _, err := b.w.WriteAt(file.Bytes, offset); err != nil {
		return &localError{fmt.Errorf("write part %d: %w", i, err)}
	}

	b.mu.Lock()
	defer b.mu.Unlock()
	b.done[i] = true
	b.written += int64(len(file.Bytes))
	if b.progress == nil {
		return nil
	}
	return b.progress.Chunk(ctx, uploader.ProgressState{Name: b.name, Part: i, PartSize: bigPartSize, Uploaded: b.written, Total: b.size})
}

// localError is a failure on this side (a full disk): another connection cannot fix it.
type localError struct{ error }

func (e *localError) Unwrap() error { return e.error }

// retryableDownload is retryable, except that a cancelled request counts as a dropped
// connection while our own context is still alive: a file connection that Telegram
// closes ends its requests with context.Canceled.
func retryableDownload(ctx context.Context, err error) bool {
	if ctx.Err() != nil {
		return false
	}
	if rpcErr, ok := tgerr.As(err); ok {
		return rpcErr.Code >= 500
	}
	return true
}

// fileInvoker returns the connections to the file servers of the document's data centre.
// Telegram holds downloads over the regular connection to a few MB/s with FLOOD_WAIT, and
// not over these; without them the download still works, more slowly.
func fileInvoker(ctx context.Context, client interface {
	FileDC(ctx context.Context, dc int) (tg.Invoker, error)
}, api *tg.Client, dc int) fileClient {
	inv, err := client.FileDC(ctx, dc)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tg-upload: ⚠️ no connection to Telegram's file servers (%v); downloading over the regular one\n", err)
		return api
	}
	return tg.NewClient(inv)
}
