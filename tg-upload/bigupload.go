package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"sync"

	"github.com/gotd/td/tdsync"
	"github.com/gotd/td/telegram/uploader"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
)

// bigUpload uploads a large file (over 10 MB) in 512 KB parts under one fixed file id
// and remembers which parts Telegram confirmed. When the connection to Telegram ends
// mid-upload, a new connection calls upload again and only the missing parts are sent:
// Telegram keeps the parts it already has for that file id, so a 1.3 GB backup does
// not start over from zero. (gotd's own uploader cannot resume: it picks a new file id
// and sends every part again.)
type bigUpload struct {
	f        *os.File
	name     string
	size     int64
	id       int64
	partSize int
	total    int

	mu       sync.Mutex
	done     []bool
	sent     int64 // confirmed bytes, for progress
	progress uploader.Progress
}

const (
	bigFileThreshold = 10 * 1024 * 1024 // Telegram's limit for saveFilePart; above it saveBigFilePart is required
	bigPartSize      = 512 * 1024       // Telegram's maximum part size
)

func newBigUpload(f *os.File, name string, size int64, id int64, progress uploader.Progress) *bigUpload {
	total := int((size + bigPartSize - 1) / bigPartSize)
	return &bigUpload{
		f: f, name: name, size: size, id: id, partSize: bigPartSize, total: total,
		done: make([]bool, total), progress: progress,
	}
}

// remaining is the number of parts Telegram has not confirmed yet.
func (b *bigUpload) remaining() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	n := 0
	for _, d := range b.done {
		if !d {
			n++
		}
	}
	return n
}

// upload sends every part not confirmed yet, with `threads` parts in flight, and
// returns the input file for messages.sendMedia once all are confirmed.
func (b *bigUpload) upload(ctx context.Context, rpc uploader.Client, threads int) (tg.InputFileClass, error) {
	g := tdsync.NewCancellableGroup(ctx)
	parts := make(chan int)

	g.Go(func(ctx context.Context) error {
		defer close(parts)
		for i := 0; i < b.total; i++ {
			b.mu.Lock()
			skip := b.done[i]
			b.mu.Unlock()
			if skip {
				continue
			}
			select {
			case parts <- i:
			case <-ctx.Done():
				return ctx.Err()
			}
		}
		return nil
	})
	for w := 0; w < threads; w++ {
		g.Go(func(ctx context.Context) error {
			buf := make([]byte, b.partSize)
			for i := range parts {
				if err := b.sendPart(ctx, rpc, i, buf); err != nil {
					return err
				}
			}
			return nil
		})
	}
	if err := g.Wait(); err != nil {
		return nil, err
	}
	if left := b.remaining(); left != 0 {
		return nil, fmt.Errorf("%d of %d parts were not confirmed", left, b.total)
	}
	return &tg.InputFileBig{ID: b.id, Parts: b.total, Name: b.name}, nil
}

func (b *bigUpload) sendPart(ctx context.Context, rpc uploader.Client, i int, buf []byte) error {
	n, err := b.f.ReadAt(buf, int64(i)*int64(b.partSize))
	if err != nil && !errors.Is(err, io.EOF) {
		return fmt.Errorf("read part %d: %w", i, err)
	}
	req := &tg.UploadSaveBigFilePartRequest{FileID: b.id, FilePart: i, FileTotalParts: b.total, Bytes: buf[:n]}
	for {
		ok, err := rpc.UploadSaveBigFilePart(ctx, req)
		if flood, ferr := tgerr.FloodWait(ctx, err); ferr != nil {
			if flood {
				continue // FloodWait already slept the time Telegram asked for
			}
			return fmt.Errorf("upload part %d: %w", i, ferr)
		}
		if ok {
			break
		}
		// false without an error: Telegram did not store the part; send it again
	}

	b.mu.Lock()
	b.done[i] = true
	b.sent += int64(n)
	state := uploader.ProgressState{ID: b.id, Name: b.name, Part: i, PartSize: b.partSize, Uploaded: b.sent, Total: b.size}
	b.mu.Unlock()
	if b.progress != nil {
		return b.progress.Chunk(ctx, state)
	}
	return nil
}
