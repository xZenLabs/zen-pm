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

func TestPrepareURLConvertsWebPToPNG(t *testing.T) {
	for _, test := range []struct {
		name        string
		pixel       color.NRGBA
		transparent bool
	}{
		{name: "opaque", pixel: color.NRGBA{R: 200, G: 40, B: 10, A: 255}},
		{name: "transparent", pixel: color.NRGBA{R: 0, G: 0, B: 0, A: 0}, transparent: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Type", "image/webp")
				_, _ = w.Write(losslessWebP(30, 20, test.pixel))
			}))
			defer server.Close()
			cache := New(t.TempDir())
			cache.client = server.Client()
			cache.allowUnsafe = true

			file, transparent, err := cache.PrepareURL(server.URL + "/thumbnail")
			if err != nil {
				t.Fatalf("PrepareURL() error = %v", err)
			}
			if transparent != test.transparent {
				t.Fatalf("PrepareURL() transparent = %t, want %t", transparent, test.transparent)
			}
			handle, err := os.Open(file)
			if err != nil {
				t.Fatal(err)
			}
			prepared, format, err := image.Decode(handle)
			handle.Close()
			if err != nil {
				t.Fatal(err)
			}
			if format != "png" || prepared.Bounds().Dx() != 30 || prepared.Bounds().Dy() != 20 {
				t.Fatalf("prepared image = %s %v, want png 30x20", format, prepared.Bounds())
			}
			// A transparent source is laid on white, as the device shows it.
			want := color.NRGBA{R: 255, G: 255, B: 255, A: 255}
			if !test.transparent {
				want = test.pixel
			}
			if got := color.NRGBAModel.Convert(prepared.At(15, 10)).(color.NRGBA); got != want {
				t.Fatalf("prepared pixel = %v, want %v", got, want)
			}
		})
	}
}

// losslessWebP returns a lossless WebP of one colour. The standard library has
// no WebP encoder, so the bitstream is written by hand: every channel has a
// prefix code of one symbol, which costs no bits per pixel.
func losslessWebP(width, height int, pixel color.NRGBA) []byte {
	var bits webPBitWriter
	bits.write(uint32(width-1), 14)
	bits.write(uint32(height-1), 14)
	bits.write(1, 1) // alpha is used
	bits.write(0, 3) // version 0
	bits.write(0, 1) // no transform
	bits.write(0, 1) // no colour cache
	bits.write(0, 1) // one group of prefix codes for the whole image
	for _, value := range []uint8{pixel.G, pixel.R, pixel.B, pixel.A} {
		bits.write(1, 1) // simple code
		bits.write(0, 1) // of one symbol
		bits.write(1, 1) // that takes 8 bits
		bits.write(uint32(value), 8)
	}
	bits.write(1, 1) // the distance code, never used, also has one symbol
	bits.write(0, 1)
	bits.write(0, 1)
	bits.write(0, 1)

	chunk := append([]byte{0x2f}, bits.data...) // VP8L signature
	if len(chunk)%2 == 1 {
		chunk = append(chunk, 0)
	}
	le32 := func(value int) []byte {
		return []byte{byte(value), byte(value >> 8), byte(value >> 16), byte(value >> 24)}
	}
	data := []byte("RIFF")
	data = append(data, le32(4+8+len(chunk))...)
	data = append(data, "WEBPVP8L"...)
	data = append(data, le32(len(chunk))...)
	return append(data, chunk...)
}

// webPBitWriter packs bits least significant first, as VP8L reads them.
type webPBitWriter struct {
	data []byte
	used uint
}

func (w *webPBitWriter) write(value uint32, count uint) {
	for i := uint(0); i < count; i++ {
		if w.used%8 == 0 {
			w.data = append(w.data, 0)
		}
		w.data[len(w.data)-1] |= byte(value>>i&1) << (w.used % 8)
		w.used++
	}
}
