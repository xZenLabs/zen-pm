package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"github.com/xZenLabs/zen-pm/internal/httpdiag"
	"github.com/xZenLabs/zen-pm/internal/pkg"
	"github.com/xZenLabs/zen-pm/internal/repo"
	"github.com/xZenLabs/zen-pm/internal/state"
)

func TestDescribeFetchErrorExplainsTheCause(t *testing.T) {
	const imageURL = "https://utfs.io/f/abc"
	get := func(err error) error {
		return fmt.Errorf("download: %w", &url.Error{Op: "Get", URL: imageURL, Err: err})
	}
	notFound := httpdiag.ResponseError(&http.Response{
		StatusCode: http.StatusNotFound, Status: "404 Not Found", Body: io.NopCloser(strings.NewReader("")),
	})
	unavailable := httpdiag.ResponseError(&http.Response{
		StatusCode: http.StatusServiceUnavailable, Body: io.NopCloser(strings.NewReader("")),
	})
	for name, tc := range map[string]struct {
		err    error
		want   string
		status int
	}{
		// The error a device without Wi-Fi gives, as logged on a Kindle.
		"offline": {
			err: get(&net.OpError{Op: "dial", Net: "tcp", Err: &net.DNSError{
				Err: "dial udp 192.168.1.1:53: connect: network is unreachable", Name: "utfs.io", Server: "192.168.1.1:53",
			}}),
			want: "No network connection. Turn on Wi-Fi, then try again.",
		},
		"unreachable": {
			err:  get(&net.OpError{Op: "dial", Net: "tcp", Err: os.NewSyscallError("connect", syscall.ENETUNREACH)}),
			want: "No network connection. Turn on Wi-Fi, then try again.",
		},
		"unknown host": {
			err:  get(&net.OpError{Op: "dial", Net: "tcp", Err: &net.DNSError{Err: "no such host", Name: "utfs.io", IsNotFound: true}}),
			want: "Could not find utfs.io. Check the network connection, then try again.",
		},
		"dns timeout": {
			err:  get(&net.OpError{Op: "dial", Net: "tcp", Err: &net.DNSError{Err: "i/o timeout", Name: "utfs.io", IsTimeout: true}}),
			want: "Could not look up utfs.io. Check the network connection and DNS settings, then try again.",
		},
		"timeout": {
			err:  get(context.DeadlineExceeded),
			want: "Timed out waiting for utfs.io. Check the network connection, then try again.",
		},
		"incomplete response": {
			err:  get(io.ErrUnexpectedEOF),
			want: "The connection closed before the download finished. Try again on a different network.",
		},
		"refused": {
			err:  get(&net.OpError{Op: "dial", Net: "tcp", Err: os.NewSyscallError("connect", syscall.ECONNREFUSED)}),
			want: "Could not connect to utfs.io. Check the network connection, then try again.",
		},
		"missing file": {
			err:    fmt.Errorf("README request: %w", notFound),
			want:   "The file is no longer on utfs.io (HTTP 404).",
			status: http.StatusNotFound,
		},
		"server error": {
			err:    fmt.Errorf("README request: %w", unavailable),
			want:   "The server at utfs.io is having problems (HTTP 503). Try again later.",
			status: http.StatusServiceUnavailable,
		},
		"other": {
			err:  errors.New("image is empty"),
			want: "image is empty",
		},
	} {
		t.Run(name, func(t *testing.T) {
			got := describeFetchError(tc.err, imageURL)
			if got.Message != tc.want || got.Status != tc.status || got.Detail != tc.err.Error() {
				t.Fatalf("describeFetchError() = %+v, want message %q status %d", got, tc.want, tc.status)
			}
		})
	}
}

func TestHandlePackageReadmeExplainsAFailedFetch(t *testing.T) {
	readmeServer := httptest.NewServer(http.NotFoundHandler())
	defer readmeServer.Close()

	t.Setenv("ZENPM_HOME", filepath.Join(t.TempDir(), "ZenPM"))
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{{
		ID: "reader", Name: "Reader", Repo: "ZenLabs", ReadmeURL: readmeServer.URL + "/README.md",
		ReleaseNotesURL: readmeServer.URL + "/RELEASE_NOTES.md",
	}}); err != nil {
		t.Fatal(err)
	}
	srv := New(st, repo.New(st), pkg.New(st, repo.New(st), "host"), 0)
	for _, target := range []string{"readme", "release-notes"} {
		rec := httptest.NewRecorder()
		request := httptest.NewRequest(http.MethodGet, "/packages/reader/"+target, nil)
		if target == "readme" {
			srv.handlePackageReadme(rec, request, "reader")
		} else {
			srv.handlePackageReleaseNotes(rec, request, "reader")
		}
		var body struct {
			Error  string `json:"error"`
			Detail string `json:"detail"`
			Status int    `json:"status"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
			t.Fatalf("%s body = %q: %v", target, rec.Body.String(), err)
		}
		if rec.Code != http.StatusBadGateway || body.Error != "The file is no longer on 127.0.0.1 (HTTP 404)." ||
			body.Status != http.StatusNotFound || !strings.Contains(body.Detail, "returned 404 Not Found") {
			t.Fatalf("%s = HTTP %d, %s", target, rec.Code, rec.Body.String())
		}
	}
}

func TestRefreshResultExplainsEachFailedSource(t *testing.T) {
	offline := &url.Error{Op: "Get", URL: "https://repo.zen-labs.org/manifest.json", Err: &net.OpError{
		Op: "dial", Net: "tcp", Err: &net.DNSError{Err: "connect: network is unreachable", Name: "repo.zen-labs.org"},
	}}
	request := httptest.NewRequest(http.MethodGet, "https://kindleforge.example/catalog.json", nil)
	unavailable := fmt.Errorf("fetch catalog: %w", httpdiag.ResponseError(&http.Response{
		StatusCode: http.StatusServiceUnavailable, Body: io.NopCloser(strings.NewReader("")), Request: request,
	}))
	result := refreshResult(&repo.RefreshError{Failed: []repo.SourceFailure{
		{Name: "ZenLabs", Err: offline},
		{Name: "KindleForge", Err: unavailable},
		{Name: "Local", Err: errors.New("manifest has no packages")},
	}, Partial: true})
	failed, _ := result["failed"].([]map[string]interface{})
	if len(failed) != 3 ||
		failed[0]["message"] != "No network connection. Turn on Wi-Fi, then try again." ||
		failed[0]["error"] != offline.Error() || failed[0]["status"] != nil ||
		failed[1]["message"] != "The server at kindleforge.example is having problems (HTTP 503). Try again later." ||
		failed[1]["status"] != http.StatusServiceUnavailable {
		t.Fatalf("refreshResult() = %#v", result)
	}
	// An error ZenPM cannot explain is kept for the logs, not shown as a reason.
	if _, ok := failed[2]["message"]; ok || failed[2]["error"] != "manifest has no packages" {
		t.Fatalf("unexplained failure = %#v", failed[2])
	}
}
