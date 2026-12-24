package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"time"

	"github.com/gotd/td/telegram/uploader"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
)

// gotd's uploader retries a part only on FLOOD_WAIT: any other error on any of the
// thousands of parts of a large file aborts the whole upload. A connection that drops
// for a moment mid-upload (seen in production: "send upload part 2067 RPC: … write
// tcp …: broken pipe" at 80% of a 1.3 GB file) then loses the file. retryClient sits
// between the uploader and the RPC client and sends a failed part again after a short
// pause; gotd reconnects underneath meanwhile. Telegram keeps the parts it already
// has, so the upload carries on where it stopped.

const (
	partAttempts   = 8                // tries per part, the first included
	partBackoffMin = 1 * time.Second  // first pause; doubled on every retry
	partBackoffMax = 30 * time.Second // pause cap (8 tries wait about 1.5 minutes in all)
)

// retryClient wraps an uploader.Client so that each part upload is retried on
// transient errors.
type retryClient struct {
	next     uploader.Client
	attempts int
	sleep    func(ctx context.Context, d time.Duration) error // injectable for tests
}

func newRetryClient(next uploader.Client) *retryClient {
	return &retryClient{next: next, attempts: partAttempts, sleep: sleepCtx}
}

func (c *retryClient) UploadSaveFilePart(ctx context.Context, req *tg.UploadSaveFilePartRequest) (bool, error) {
	return c.retry(ctx, req.FilePart, func() (bool, error) { return c.next.UploadSaveFilePart(ctx, req) })
}

func (c *retryClient) UploadSaveBigFilePart(ctx context.Context, req *tg.UploadSaveBigFilePartRequest) (bool, error) {
	return c.retry(ctx, req.FilePart, func() (bool, error) { return c.next.UploadSaveBigFilePart(ctx, req) })
}

func (c *retryClient) retry(ctx context.Context, part int, send func() (bool, error)) (bool, error) {
	return retryPart(ctx, part, c.attempts, c.sleep, retryable, send)
}

// retryPart calls do until it succeeds, fails with an error that `again` does not accept,
// or has been tried `attempts` times, with a growing pause in between.
func retryPart[T any](ctx context.Context, part, attempts int, sleep func(context.Context, time.Duration) error, again func(context.Context, error) bool, do func() (T, error)) (T, error) {
	backoff := partBackoffMin
	for attempt := 1; ; attempt++ {
		res, err := do()
		if err == nil || attempt >= attempts || !again(ctx, err) {
			return res, err
		}
		fmt.Fprintf(os.Stderr, "tg-upload: ⚠️ part %d failed (try %d/%d), retrying in %s: %v\n", part, attempt, attempts, backoff, err)
		if serr := sleep(ctx, backoff); serr != nil {
			return res, err
		}
		backoff = min(backoff*2, partBackoffMax)
	}
}

// retryable reports whether a part upload error is worth another try: a network or
// connection error, or a Telegram server-side error (500 and up). FLOOD_WAIT (420) is
// left to gotd's own loop, which already waits it out; any other Telegram error (a
// bad request, a missing permission) is permanent; a cancelled or expired context
// ends the upload.
func retryable(ctx context.Context, err error) bool {
	if ctx.Err() != nil || errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}
	if rpcErr, ok := tgerr.As(err); ok {
		return rpcErr.Code >= 500
	}
	return true
}

func sleepCtx(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

// transferTimeout bounds one upload or download: an hour, plus the time the file takes at
// 512 KB/s (a 2000 MiB file gets about two hours).
func transferTimeout(size int64) time.Duration {
	return time.Hour + time.Duration(size/(512*1024))*time.Second
}
