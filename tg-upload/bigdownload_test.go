package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"math/rand/v2"
	"os"
	"path/filepath"
	"sync"
	"testing"

	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
)

// fakeFiles serves a file the way upload.getFile does; fail may answer instead.
type fakeFiles struct {
	data []byte
	fail func(part int) (tg.UploadFileClass, error)

	mu    sync.Mutex
	asked map[int]int
}

func (f *fakeFiles) UploadGetFile(_ context.Context, req *tg.UploadGetFileRequest) (tg.UploadFileClass, error) {
	part := int(req.Offset / bigPartSize)
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.asked == nil {
		f.asked = map[int]int{}
	}
	f.asked[part]++
	if f.fail != nil {
		if res, err := f.fail(part); res != nil || err != nil {
			return res, err
		}
	}
	end := min(req.Offset+int64(req.Limit), int64(len(f.data)))
	return &tg.UploadFile{Bytes: f.data[req.Offset:end]}, nil
}

func randomBytes(n int) []byte {
	r, b := rand.New(rand.NewPCG(1, 2)), make([]byte, n)
	for i := range b {
		b[i] = byte(r.Uint32())
	}
	return b
}

func tempFile(t *testing.T) *os.File {
	t.Helper()
	f, err := os.Create(filepath.Join(t.TempDir(), "backup"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
	return f
}

func content(t *testing.T, f *os.File) []byte {
	t.Helper()
	b, err := io.ReadAll(io.NewSectionReader(f, 0, 1<<30))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestBigDownloadResumes(t *testing.T) {
	data := randomBytes(9*bigPartSize + 1234) // the last part is a short one
	out := tempFile(t)
	d := newBigDownload(out, "backup", int64(len(data)), nil)

	// First connection: ends for good at part 5.
	broken := &fakeFiles{data: data, fail: func(part int) (tg.UploadFileClass, error) {
		if part == 5 {
			return nil, tgerr.New(400, "FILE_REFERENCE_EXPIRED")
		}
		return nil, nil
	}}
	err := d.download(context.Background(), broken, nil, 1)
	if !tgerr.Is(err, "FILE_REFERENCE_EXPIRED") || !retryableDownloadSession(err) {
		t.Fatalf("first connection: got %v, want an error worth a new connection", err)
	}
	missing := d.missing()
	if len(missing) != 5 || missing[0] != 5 {
		t.Fatalf("missing parts after the first connection: %v", missing)
	}

	// Second connection: only the missing parts are asked for, and the file is complete.
	good := &fakeFiles{data: data}
	if err := d.download(context.Background(), good, nil, downloadThreads); err != nil {
		t.Fatal(err)
	}
	for part := range 10 {
		want := 0
		if part >= 5 {
			want = 1
		}
		if good.asked[part] != want {
			t.Errorf("part %d asked %d times by the second connection, want %d", part, good.asked[part], want)
		}
	}
	if left := d.missing(); len(left) != 0 {
		t.Errorf("still missing: %v", left)
	}
	if !bytes.Equal(content(t, out), data) {
		t.Error("the downloaded file differs from the original")
	}
}

func TestBigDownloadRefusesIncompletePart(t *testing.T) {
	data := randomBytes(3 * bigPartSize)
	d := newBigDownload(tempFile(t), "backup", int64(len(data)), nil)
	short := &fakeFiles{data: data, fail: func(part int) (tg.UploadFileClass, error) {
		if part == 1 {
			return &tg.UploadFile{Bytes: data[:100]}, nil
		}
		return nil, nil
	}}
	if err := d.download(context.Background(), short, nil, 1); err == nil {
		t.Fatal("a part with missing bytes was accepted")
	}
	if missing := d.missing(); len(missing) == 0 || missing[0] != 1 {
		t.Errorf("the short part is not missing: %v", missing)
	}
}

func TestBigDownloadRetriesDroppedConnection(t *testing.T) {
	data := randomBytes(2 * bigPartSize)
	out := tempFile(t)
	d := newBigDownload(out, "backup", int64(len(data)), nil)
	// What gotd returns when Telegram closes a file connection.
	dropped := false
	files := &fakeFiles{data: data, fail: func(part int) (tg.UploadFileClass, error) {
		if part == 1 && !dropped {
			dropped = true
			return nil, errors.Join(errors.New("engine forcibly closed"), context.Canceled)
		}
		return nil, nil
	}}
	if err := d.download(context.Background(), files, nil, downloadThreads); err != nil {
		t.Fatal(err)
	}
	if !dropped || !bytes.Equal(content(t, out), data) {
		t.Error("the part of the dropped connection was not fetched again")
	}
}

func TestRetryableDownloadSession(t *testing.T) {
	for name, tc := range map[string]struct {
		err  error
		want bool
	}{
		"network error":          {io.ErrUnexpectedEOF, true},
		"telegram server error":  {tgerr.New(500, "INTERNAL"), true},
		"expired file reference": {tgerr.New(400, "FILE_REFERENCE_EXPIRED"), true},
		"bad request":            {tgerr.New(400, "MESSAGE_ID_INVALID"), false},
		"refused message":        {errors.Join(errRefused, errOtherSender), false},
		"disk full":              {&localError{errors.New("no space left on device")}, false},
	} {
		if got := retryableDownloadSession(tc.err); got != tc.want {
			t.Errorf("%s: got %v, want %v", name, got, tc.want)
		}
	}
}
