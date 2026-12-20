package server

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/xZenLabs/zen-pm/internal/releases"
	"github.com/xZenLabs/zen-pm/internal/repo"
)

func TestKOReaderUpdateProgress(t *testing.T) {
	for _, cancel := range []bool{false, true} {
		t.Run(fmt.Sprintf("cancel=%t", cancel), func(t *testing.T) {
			resume := make(chan struct{})
			source := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Write([]byte("half"))
				w.(http.Flusher).Flush() // unknown length, use the GitHub asset size
				select {
				case <-resume:
					w.Write([]byte("done"))
				case <-r.Context().Done():
				}
			}))
			defer source.Close()
			s := New(nil, nil, nil, 0)
			s.KOReaderUpdateDir = filepath.Join(t.TempDir(), "tmp")
			id, ctx := s.startPackageOperation("zenpm-koreader", "update")
			defer s.cancelPackageOperation(id)
			asset := releases.ReleaseAsset{URL: source.URL, Size: 8, Digest: "digest"}
			done := make(chan struct{})
			var update *koreaderUpdate
			var err error
			go func() {
				defer close(done)
				update, err = s.stageKOReaderUpdate(ctx, id, "v2.0", asset, repo.FetchToFileContext)
				s.finishPackageOperation(id, err)
			}()
			deadline := time.Now().Add(3 * time.Second)
			for {
				rec := httptest.NewRecorder()
				s.handlePackageOperation(rec, httptest.NewRequest(http.MethodGet, "/package-operations/"+id, nil))
				var status packageOperation
				if e := json.Unmarshal(rec.Body.Bytes(), &status); e != nil {
					t.Fatal(e)
				}
				if status.Status == "running" && status.Stage == "downloading" && status.BytesDone == 4 && status.BytesTotal == 8 {
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("missing partial progress: %+v", status)
				}
				time.Sleep(time.Millisecond)
			}
			if cancel {
				s.cancelPackageOperation(id)
			} else {
				close(resume)
			}
			<-done
			if cancel {
				files, readErr := os.ReadDir(s.KOReaderUpdateDir)
				if readErr != nil || len(files) != 0 || err == nil || update != nil || s.packageOps[id].Status != "cancelled" {
					t.Fatalf("cancel left %+v, files %v, err %v", update, files, err)
				}
				return
			}
			if err != nil || update.Version != "2.0" || update.Digest != asset.Digest {
				t.Fatalf("update = %+v, err = %v", update, err)
			}
			data, err := os.ReadFile(filepath.Join(s.KOReaderUpdateDir, update.Archive))
			if err != nil || string(data) != "halfdone" {
				t.Fatalf("archive = %q, err = %v", data, err)
			}
		})
	}
}
