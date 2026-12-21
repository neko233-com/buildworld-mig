package api

import (
	"net/http"
	"net/http/httptest"
	"testing"
	"testing/fstest"
)

func TestStaticAssetCachingSeparatesHashedAssetsFromEntryPoints(t *testing.T) {
	static := fstest.MapFS{
		"index.html":           &fstest.MapFile{Data: []byte("<!doctype html><html><head></head><body></body></html>")},
		"assets/api-abc123.js": &fstest.MapFile{Data: []byte("console.log(1)")},
	}
	router := NewRouter(Deps{StaticFS: static})

	asset := httptest.NewRecorder()
	router.ServeHTTP(asset, httptest.NewRequest(http.MethodGet, "/assets/api-abc123.js", nil))
	if asset.Code != http.StatusOK || asset.Header().Get("Cache-Control") != "public, max-age=31536000, immutable" {
		t.Fatalf("asset response = %d cache=%q", asset.Code, asset.Header().Get("Cache-Control"))
	}

	for _, path := range []string{"/", "/index.html", "/builds/1"} {
		response := httptest.NewRecorder()
		router.ServeHTTP(response, httptest.NewRequest(http.MethodGet, path, nil))
		if response.Code != http.StatusOK || response.Header().Get("Cache-Control") != "no-cache" {
			t.Fatalf("%s response = %d cache=%q", path, response.Code, response.Header().Get("Cache-Control"))
		}
	}
}
