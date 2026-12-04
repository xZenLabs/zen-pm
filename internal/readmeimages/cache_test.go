package readmeimages

import (
	"errors"
	"image"
	"image/color"
	"image/png"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/xZenLabs/zen-pm/internal/httpdiag"
)

func TestReferencesResolvesMarkdownAndHTMLImages(t *testing.T) {
	cache := New(t.TempDir())
	refs := cache.References(`![First](images/first.png "title")
<img alt="Second" src='../shared/second.svg'>
![Ignored](http://example.invalid/insecure.png)
![Private](https://127.0.0.1/private.png)`, "https://example.invalid/packages/demo/")

	for _, rawURL := range []string{
		"https://example.invalid/packages/demo/images/first.png",
		"https://example.invalid/packages/shared/second.svg",
	} {
		ref := refs[rawURL]
		if filepath.Dir(ref) != cache.dir || filepath.Ext(ref) != ".ref" {
			t.Fatalf("reference for %s = %q", rawURL, ref)
		}
	}
	if len(refs) != 2 {
		t.Fatalf("references = %#v", refs)
	}
}

func TestPrepareDownloadsResizesAndCachesRasterImage(t *testing.T) {
	var downloads int
	server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		downloads++
		w.Header().Set("Content-Type", "image/png")
		input := image.NewNRGBA(image.Rect(0, 0, 2000, 1000))
		input.SetNRGBA(0, 0, color.NRGBA{R: 255, A: 255})
		if err := png.Encode(w, input); err != nil {
			t.Fatal(err)
		}
	}))
	defer server.Close()

	cache := New(filepath.Join(t.TempDir(), "cache with spaces"))
	cache.client = server.Client()
	cache.allowUnsafe = true
	refs := cache.References("![Large]("+server.URL+"/large.png)", "https://example.invalid/")
	if file, _, ok := cache.CachedURL(server.URL + "/large.png"); ok || downloads != 0 {
		t.Fatalf("CachedURL() before a download = %q after %d requests; want a miss and no request", file, downloads)
	}
	if err := cache.Prepare(refs); err != nil {
		t.Fatal(err)
	}

	ref := refs[server.URL+"/large.png"]
	file, width, height, transparent, failed := readRef(ref)
	if failed || file == "" {
		t.Fatalf("prepared ref = %q, failed=%v", file, failed)
	}
	if !transparent {
		t.Fatal("transparent source was not detected")
	}
	if width != 1200 || height != 600 {
		t.Fatalf("prepared ref dimensions = %dx%d", width, height)
	}
	handle, err := os.Open(file)
	if err != nil {
		t.Fatal(err)
	}
	config, format, err := image.DecodeConfig(handle)
	handle.Close()
	if err != nil {
		t.Fatal(err)
	}
	if format != "png" || config.Width != 1200 || config.Height != 600 {
		t.Fatalf("prepared image = %s %dx%d", format, config.Width, config.Height)
	}
	if fileFromURL, transparent, err := cache.PrepareURL(server.URL + "/large.png"); err != nil || fileFromURL != file || !transparent {
		t.Fatalf("PrepareURL() = %q, transparent=%t, %v; want %q, true", fileFromURL, transparent, err, file)
	}
	if cachedFile, transparent, ok := cache.CachedURL(server.URL + "/large.png"); !ok || cachedFile != file || !transparent || downloads != 1 {
		t.Fatalf("CachedURL() = %q, transparent=%t, ok=%t after %d requests; want %q, true, true after 1", cachedFile, transparent, ok, downloads, file)
	}

	handle, err = os.Open(file)
	if err != nil {
		t.Fatal(err)
	}
	prepared, _, err := image.Decode(handle)
	handle.Close()
	if err != nil {
		t.Fatal(err)
	}
	r, g, b, a := prepared.At(1199, 599).RGBA()
	if r != 0xffff || g != 0xffff || b != 0xffff || a != 0xffff {
		t.Fatalf("transparent preview background = %#x %#x %#x %#x, want opaque white", r, g, b, a)
	}

	if err := cache.Prepare(refs); err != nil {
		t.Fatal(err)
	}
	if downloads != 1 {
		t.Fatalf("downloads = %d, want cached image to avoid second request", downloads)
	}
}

func TestPrepareKeepsTheStatusOfAFailedDownload(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Thumbnails identify ZenPM the same way its other requests do.
		if got := r.Header.Get("User-Agent"); got != httpdiag.UserAgent {
			t.Errorf("User-Agent = %q, want %q", got, httpdiag.UserAgent)
		}
		w.Header().Set("Retry-After", "60")
		w.WriteHeader(http.StatusTooManyRequests)
	}))
	defer srv.Close()
	cache := New(t.TempDir())
	cache.allowUnsafe = true

	// A caller needs the status and the wait to honour a rate limit.
	_, _, err := cache.PrepareURL(srv.URL + "/thumbnail.png")
	var status *httpdiag.StatusError
	if !errors.As(err, &status) || status.StatusCode != http.StatusTooManyRequests || status.RetryAfter != time.Minute {
		t.Fatalf("PrepareURL() error = %v, want an HTTP 429 with a one minute wait", err)
	}
}

func TestPrepareReportsEveryFailureInURLOrder(t *testing.T) {
	cache := New(t.TempDir())
	refs := map[string]string{
		"http://example.invalid/second.png": filepath.Join(cache.dir, "second.ref"),
		"http://example.invalid/first.png":  filepath.Join(cache.dir, "first.ref"),
	}
	err := cache.Prepare(refs)
	if err == nil {
		t.Fatal("Prepare() error = nil")
	}
	want := strings.Join([]string{
		"http://example.invalid/first.png: unsafe image URL",
		"http://example.invalid/second.png: unsafe image URL",
	}, "\n")
	if err.Error() != want {
		t.Fatalf("Prepare() error = %q, want %q", err, want)
	}
}
