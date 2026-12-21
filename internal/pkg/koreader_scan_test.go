package pkg

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/xZenLabs/zen-pm/internal/repo"
	"github.com/xZenLabs/zen-pm/internal/state"
)

func TestScanKOReaderPluginsRecordsMatchedExternalPlugins(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{
		{ID: "mapped-package", Name: "Mapped", Version: "9.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "mapped"},
		{ID: "mapped", Name: "ID Match", Version: "9.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "another-module"},
		{ID: "fallback", Name: "Fallback", Version: "9.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"}},
		{ID: "hello-package", Name: "Hello", Version: "9.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "hello"},
		{ID: "patch-package", Name: "Patch", Version: "9.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "patch", Category: "patches"},
	})
	writeKOReaderPlugin(t, plugins, "mapped", `return { version = "1.2.3" }`)
	writeKOReaderPlugin(t, plugins, "fallback", `return { fullname = "Fallback" }`)
	writeKOReaderPlugin(t, plugins, "hello", `return { version = "99.0.0" }`)
	writeKOReaderPlugin(t, plugins, "patch", `return { version = "99.0.0" }`)
	writeKOReaderPlugin(t, plugins, "unmatched", `return { version = "99.0.0" }`)
	if err := os.Mkdir(filepath.Join(plugins, "not-a-plugin"), 0755); err != nil {
		t.Fatal(err)
	}

	result, err := manager.ScanKOReaderPlugins(nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Scanned != 4 || result.Matched != 2 || result.Added != 4 || result.Updated != 0 {
		t.Fatalf("scan result = %+v", result)
	}

	installed, err := st.ReadInstalled()
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]state.InstalledEntry{}
	for _, entry := range installed {
		got[entry.ID] = entry
		if entry.LauncherAddPending {
			t.Fatalf("scan-discovered plugin marked for Launcher: %#v", entry)
		}
	}
	if got["mapped-package"].Version != "1.2.3" || got["fallback"].Version != "0.0.0" ||
		got["unmatched"].Version != "99.0.0" || got["unmatched"].Name != "unmatched" ||
		got["unmatched"].InstallPath != filepath.Join(plugins, "unmatched.koplugin") ||
		got["patch"].InstallPath != filepath.Join(plugins, "patch.koplugin") || len(got) != 4 {
		t.Fatalf("installed = %#v, want matched and unmatched plugin directories", got)
	}
}

func TestKOReaderPluginCatalogExcludesResourcePackages(t *testing.T) {
	_, byID := koreaderPluginCatalog([]*repo.CatalogEntry{
		{ID: "plugin", Platforms: []string{"koreader"}},
		{ID: "font", Category: "fonts", Platforms: []string{"koreader"}},
		{ID: "wallpaper", Category: "wallpapers", Platforms: []string{"koreader"}},
		{ID: "screensaver", Category: "screensavers", Platforms: []string{"koreader"}},
	})
	if len(byID) != 1 || byID["plugin"] == nil {
		t.Fatalf("KOReader plugin catalog = %#v, want only plugin", byID)
	}
}

func TestScanKOReaderPluginsMatchesSharedModuleByVersion(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{
		{ID: "zlibrary", Name: "OctoNezd Zlibrary", Version: "1.1.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "zlibrary"},
		{ID: "zlibrary-2", Name: "ZlibraryKO Zlibrary", Version: "1.0.41-7779138817115c22c74fe1c0630436b1f0fb63ff", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "zlibrary"},
	})
	writeKOReaderPlugin(t, plugins, "zlibrary", `return { version = "1.0.41" }`)
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "zlibrary", Name: "OctoNezd Zlibrary", Version: "1.1.0", Repo: "ZenLabs", Asset: "zlibrary.koplugin.zip",
		InstallPath: filepath.Join(plugins, "zlibrary.koplugin"),
	}); err != nil {
		t.Fatal(err)
	}

	result, err := manager.ScanKOReaderPlugins(nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Scanned != 1 || result.Matched != 1 || result.Added != 1 {
		t.Fatalf("scan result = %+v", result)
	}
	if installed, version := st.IsInstalled("zlibrary-2"); !installed || version != "1.0.41" {
		t.Fatalf("ZlibraryKO plugin = %t %q, want installed version 1.0.41", installed, version)
	}
	if installed, _ := st.IsInstalled("zlibrary"); installed {
		t.Fatal("OctoNezd fork was incorrectly recorded as installed")
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 1 || installed[0].ID != "zlibrary-2" {
		t.Fatalf("installed plugins = %#v, %v", installed, err)
	}
}

func TestScanKOReaderPluginsDoesNotMatchSharedModuleWithoutIdentity(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{
		{ID: "zlibrary", Name: "OctoNezd Zlibrary", Version: "1.1.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "zlibrary"},
		{ID: "zlibrary-2", Name: "ZlibraryKO Zlibrary", Version: "1.0.41", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "zlibrary"},
	})
	writeKOReaderPlugin(t, plugins, "zlibrary", `return { fullname = "Z-library" }`)

	result, err := manager.ScanKOReaderPlugins(nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Matched != 0 || result.Added != 1 {
		t.Fatalf("scan result = %+v", result)
	}
	if installed, _ := st.IsInstalled("zlibrary"); installed {
		t.Fatal("ambiguous plugin was assigned to OctoNezd fork")
	}
	if installed, _ := st.IsInstalled("zlibrary-2"); installed {
		t.Fatal("ambiguous plugin was assigned to ZlibraryKO fork")
	}
	if installed, version := st.IsInstalled("local-plugin:zlibrary"); !installed || version != "0.0.0" {
		t.Fatalf("unmanaged Zlibrary plugin = %t %q, want installed unknown version", installed, version)
	}
}

func TestScanKOReaderPluginsKeepsTrackedSharedModuleWithoutMetadata(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{
		{ID: "zlibrary", Name: "OctoNezd Zlibrary", Version: "1.1.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "zlibrary"},
		{ID: "zlibrary-2", Name: "ZlibraryKO Zlibrary", Version: "1.0.41", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "zlibrary"},
	})
	pluginPath := writeKOReaderPlugin(t, plugins, "zlibrary", `return { fullname = "Z-library" }`)
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "zlibrary-2", Name: "ZlibraryKO Zlibrary", Version: "1.0.41", Repo: "ZenLabs", Asset: "zlibrary_plugin_v1.0.41.zip",
	}); err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "local-plugin:zlibrary", Name: "zlibrary", InstallPath: filepath.Dir(pluginPath),
	}); err != nil {
		t.Fatal(err)
	}

	result, err := manager.ScanKOReaderPlugins(nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Matched != 1 {
		t.Fatalf("scan result = %+v, want one catalog match", result)
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 1 || installed[0].ID != "zlibrary-2" || installed[0].Version != "1.0.41" || installed[0].InstallPath != filepath.Dir(pluginPath) {
		t.Fatalf("installed plugins = %#v, %v", installed, err)
	}
}

func TestScanKOReaderPluginsReadsVersionFallbackFiles(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{
		{ID: "version-file", Name: "Version File", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "version-file"},
		{ID: "build-info", Name: "Build Info", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "build-info"},
	})
	versionPath := writeKOReaderPlugin(t, plugins, "version-file", `return { fullname = "Version File" }`)
	if err := os.WriteFile(filepath.Join(filepath.Dir(versionPath), "VERSION"), []byte(" 1.2.3\n"), 0644); err != nil {
		t.Fatal(err)
	}
	buildInfoPath := writeKOReaderPlugin(t, plugins, "build-info", `return { fullname = "Build Info" }`)
	if err := os.WriteFile(filepath.Join(filepath.Dir(buildInfoPath), "BUILD_INFO.json"), []byte(`{"version":"4.5.6"}`), 0644); err != nil {
		t.Fatal(err)
	}

	if _, err := manager.ScanKOReaderPlugins(nil); err != nil {
		t.Fatal(err)
	}
	if _, version := st.IsInstalled("version-file"); version != "1.2.3" {
		t.Fatalf("VERSION version = %q, want 1.2.3", version)
	}
	if _, version := st.IsInstalled("build-info"); version != "4.5.6" {
		t.Fatalf("BUILD_INFO.json version = %q, want 4.5.6", version)
	}
}

func TestScanKOReaderPluginsKeepsKnownInstalledVersionWhenMetadataHasNone(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "reader", Name: "Reader", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "reader",
	}})
	writeKOReaderPlugin(t, plugins, "reader", `return { fullname = "Reader" }`)
	if err := st.AppendInstalled(state.InstalledEntry{ID: "reader", Name: "Reader", Version: "1.2.3", Repo: "ZenLabs"}); err != nil {
		t.Fatal(err)
	}

	result, err := manager.ScanKOReaderPlugins(nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Updated != 1 {
		t.Fatalf("scan result = %+v, want install path update", result)
	}
	if _, version := st.IsInstalled("reader"); version != "1.2.3" {
		t.Fatalf("installed version = %q, want 1.2.3", version)
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 1 || installed[0].InstallPath != filepath.Join(plugins, "reader.koplugin") {
		t.Fatalf("installed plugin = %#v, %v", installed, err)
	}
}

func TestScanKOReaderPluginsTracksZenPMRebuild(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "zenpm", Name: "ZenPM", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "zenpm",
	}})
	path := writeKOReaderPlugin(t, plugins, "zenpm", `return { version = "1.7.6" }`)
	for _, version := range []string{"1.7.6", "1.7.4", "1.7.5"} {
		if err := os.WriteFile(filepath.Join(filepath.Dir(path), "VERSION"), []byte(version+"\n"), 0644); err != nil {
			t.Fatal(err)
		}
		if _, err := manager.ScanKOReaderPlugins(nil); err != nil {
			t.Fatal(err)
		}
		if _, got := st.IsInstalled("zenpm"); got != version {
			t.Fatalf("installed ZenPM = %q, want %q", got, version)
		}
	}
}

func TestScanKOReaderPluginsKeepsHigherTrackedReleaseWhenMetadataLags(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "reader", Name: "Reader", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "reader",
	}})
	writeKOReaderPlugin(t, plugins, "reader", `return { version = "6.5.0" }`)
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "reader", Name: "Reader", Version: "v6.5.1", Repo: "ZenLabs", Asset: "reader.koplugin.zip",
	}); err != nil {
		t.Fatal(err)
	}

	if _, err := manager.ScanKOReaderPlugins(nil); err != nil {
		t.Fatal(err)
	}
	if _, version := st.IsInstalled("reader"); version != "v6.5.1" {
		t.Fatalf("installed version = %q, want v6.5.1", version)
	}
}

func TestScanKOReaderPluginsReconcilesCanonicalModuleAlias(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "zen-ui", Name: "ZenOS", Repo: "ZenLabs", Platforms: []string{"koreader"},
		PluginModule: "zenos", PluginModuleAliases: []string{"zen_ui"},
		SourceAsset: "zenos.koplugin.zip", SourceAssetAliases: []string{"zen_ui.koplugin.zip"},
	}})
	writeKOReaderPlugin(t, plugins, "zenos", `return { version = "3.0.0" }`)
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "zen-ui", Name: "Zen UI", Version: "3.0.0", Repo: "ZenLabs",
		Asset: "zen_ui.koplugin.zip", InstallPath: filepath.Join(plugins, "zen_ui.koplugin"),
	}); err != nil {
		t.Fatal(err)
	}

	result, err := manager.ScanKOReaderPlugins(nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Matched != 1 || result.Updated != 1 {
		t.Fatalf("scan result = %+v", result)
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 1 {
		t.Fatalf("installed = %#v, %v", installed, err)
	}
	if installed[0].ID != "zen-ui" || installed[0].Name != "ZenOS" || installed[0].Asset != "zenos.koplugin.zip" || installed[0].InstallPath != filepath.Join(plugins, "zenos.koplugin") {
		t.Fatalf("reconciled install = %#v", installed[0])
	}
}

func TestScanKOReaderPluginsTracksLegacyModuleAlias(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "zen-ui", Name: "ZenOS", Repo: "ZenLabs", Platforms: []string{"koreader"},
		PluginModule: "zenos", PluginModuleAliases: []string{"zen_ui"},
		SourceAsset: "zenos.koplugin.zip", SourceAssetAliases: []string{"zen_ui.koplugin.zip"},
	}})
	writeKOReaderPlugin(t, plugins, "zen_ui", `return { version = "2.5.4" }`)

	if _, err := manager.ScanKOReaderPlugins(nil); err != nil {
		t.Fatal(err)
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 1 || installed[0].ID != "zen-ui" || installed[0].Asset != "zen_ui.koplugin.zip" || installed[0].InstallPath != filepath.Join(plugins, "zen_ui.koplugin") {
		t.Fatalf("tracked legacy install = %#v, %v", installed, err)
	}
}

func TestScanKOReaderPluginsPreservesTrackedAliasSymlink(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlink semantics differ on Windows")
	}
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "zen-ui", Name: "ZenOS", Repo: "ZenLabs", Platforms: []string{"koreader"},
		PluginModule: "zenos", PluginModuleAliases: []string{"zen_ui"},
		SourceAsset: "zenos.koplugin.zip", SourceAssetAliases: []string{"zen_ui.koplugin.zip"},
	}})
	if err := os.MkdirAll(plugins, 0755); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(t.TempDir(), "zen-ui-target")
	if err := os.MkdirAll(target, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(target, "_meta.lua"), []byte(`return { version = "2.5.4" }`), 0644); err != nil {
		t.Fatal(err)
	}
	legacyPath := filepath.Join(plugins, "zen_ui.koplugin")
	if err := os.Symlink(target, legacyPath); err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "zen-ui", Name: "ZenOS", Version: "2.5.4", Repo: "ZenLabs",
		Asset: "zen_ui.koplugin.zip", InstallPath: legacyPath,
	}); err != nil {
		t.Fatal(err)
	}

	result, err := manager.ScanKOReaderPlugins(nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Scanned != 1 || result.Matched != 1 {
		t.Fatalf("scan result = %+v", result)
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 1 || installed[0].ID != "zen-ui" || installed[0].InstallPath != legacyPath {
		t.Fatalf("tracked symlink install = %#v, %v", installed, err)
	}
}

func TestScanKOReaderPluginsRejectsCanonicalAndAliasRootsBeforeTracking(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "zen-ui", Name: "ZenOS", Repo: "ZenLabs", Platforms: []string{"koreader"},
		PluginModule: "zenos", PluginModuleAliases: []string{"zen_ui"},
	}})
	writeKOReaderPlugin(t, plugins, "zenos", `return { version = "3.0.0" }`)
	writeKOReaderPlugin(t, plugins, "zen_ui", `return { version = "3.0.0" }`)

	if _, err := manager.ScanKOReaderPlugins(nil); err == nil || !strings.Contains(err.Error(), "multiple KOReader plugin directories") {
		t.Fatalf("ScanKOReaderPlugins() error = %v", err)
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 0 {
		t.Fatalf("installed changed before duplicate detection: %#v, %v", installed, err)
	}
}

func TestScanKOReaderPluginsRejectsAliasSymlinkDuplicateBeforeTracking(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("symlink semantics differ on Windows")
	}
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "zen-ui", Name: "ZenOS", Repo: "ZenLabs", Platforms: []string{"koreader"},
		PluginModule: "zenos", PluginModuleAliases: []string{"zen_ui"},
	}})
	canonicalPath := filepath.Dir(writeKOReaderPlugin(t, plugins, "zenos", `return { version = "3.0.0" }`))
	target := filepath.Join(t.TempDir(), "zen-ui-target")
	if err := os.MkdirAll(target, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(target, "_meta.lua"), []byte(`return { version = "3.0.0" }`), 0644); err != nil {
		t.Fatal(err)
	}
	legacyPath := filepath.Join(plugins, "zen_ui.koplugin")
	if err := os.Symlink(target, legacyPath); err != nil {
		t.Fatal(err)
	}
	want := state.InstalledEntry{
		ID: "zen-ui", Name: "ZenOS", Version: "3.0.0", Repo: "ZenLabs",
		Asset: "zenos.koplugin.zip", InstallPath: canonicalPath,
	}
	if err := st.AppendInstalled(want); err != nil {
		t.Fatal(err)
	}

	if _, err := manager.ScanKOReaderPlugins(nil); err == nil || !strings.Contains(err.Error(), "multiple KOReader plugin directories") {
		t.Fatalf("ScanKOReaderPlugins() error = %v", err)
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 1 || installed[0].ID != want.ID || installed[0].Asset != want.Asset || installed[0].InstallPath != want.InstallPath {
		t.Fatalf("installed changed before symlink duplicate detection: %#v, %v", installed, err)
	}
	if _, err := os.Stat(canonicalPath); err != nil {
		t.Fatalf("canonical root changed after rejected scan: %v", err)
	}
	if _, err := os.Lstat(legacyPath); err != nil {
		t.Fatalf("alias symlink changed after rejected scan: %v", err)
	}
}

func TestScanKOReaderPluginsRemovesPreviouslyScannedPluginMissingFromDisk(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "reader", Name: "Reader", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "reader",
	}})
	writeKOReaderPlugin(t, plugins, "reader", `return { version = "1.2.3" }`)
	if _, err := manager.ScanKOReaderPlugins(nil); err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "host-package", Name: "Host Package", Version: "1.0.0", Repo: "ZenLabs", InstallPath: "/opt/host-package",
	}); err != nil {
		t.Fatal(err)
	}

	if err := os.RemoveAll(filepath.Join(plugins, "reader.koplugin")); err != nil {
		t.Fatal(err)
	}
	if _, err := manager.ScanKOReaderPlugins(nil); err != nil {
		t.Fatal(err)
	}

	if installed, _ := st.IsInstalled("reader"); installed {
		t.Fatal("manually removed plugin remains installed")
	}
	if installed, _ := st.IsInstalled("host-package"); !installed {
		t.Fatal("non-plugin package was removed during plugin scan")
	}
}

func TestUninstallUnmatchedKOReaderPluginRemovesDetectedDirectory(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "local-plugin", Name: "Different Host Package", Repo: "ZenLabs", Platforms: []string{"host"},
	}})
	writeKOReaderPlugin(t, plugins, "local-plugin", `return { version = "1.2.3" }`)

	if _, err := manager.ScanKOReaderPlugins(nil); err != nil {
		t.Fatal(err)
	}
	if err := manager.Uninstall("local-plugin", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(plugins, "local-plugin.koplugin")); !os.IsNotExist(err) {
		t.Fatalf("unmatched plugin directory remains after uninstall: %v", err)
	}
	if installed, _ := st.IsInstalled("local-plugin"); installed {
		t.Fatal("unmatched plugin remains installed after uninstall")
	}
}

func TestScanKOReaderPluginsRescansExternalChanges(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "reader", Name: "Reader", Version: "9.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "reader",
	}})
	meta := writeKOReaderPlugin(t, plugins, "reader", `return { version = "1.0.0" }`)

	if result, err := manager.ScanKOReaderPlugins(nil); err != nil || result.Added != 1 {
		t.Fatalf("first scan = %+v, %v", result, err)
	}
	// An existing installation's legacy marker must not prevent future scans.
	if err := st.WriteValue("koreader_plugins_scanned", "3"); err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalled(state.InstalledEntry{
		ID: "reader", Name: "Reader", Version: "1.0.0", Repo: "ZenLabs", Asset: "reader-armv7.koplugin.zip", AssetArch: "armv7",
	}); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(meta, []byte(`return { version = "2.0.0" }`), 0644); err != nil {
		t.Fatal(err)
	}
	writeKOReaderPlugin(t, plugins, "storefront-installed", `return { version = "1.0.0" }`)
	if result, err := manager.ScanKOReaderPlugins(nil); err != nil || result.Updated != 1 || result.Added != 1 {
		t.Fatalf("second automatic scan = %+v, %v; want one update and one addition", result, err)
	}
	if _, version := st.IsInstalled("reader"); version != "2.0.0" {
		t.Fatalf("version after automatic scan = %q, want 2.0.0", version)
	}
	installed, err := st.ReadInstalled()
	if err != nil || len(installed) != 2 || installed[0].Asset != "reader-armv7.koplugin.zip" || installed[0].AssetArch != "armv7" {
		t.Fatalf("installed after automatic scan = %#v, %v", installed, err)
	}
	if result, err := manager.ScanKOReaderPlugins(nil); err != nil || result.Updated != 0 || result.Added != 0 {
		t.Fatalf("unchanged manual scan = %+v, %v", result, err)
	}
	if err := st.WriteCatalog([]state.CatalogEntry{
		{ID: "reader", Name: "Reader", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "reader"},
		{ID: "new-catalog-id", Name: "Storefront Installed", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "storefront-installed"},
	}); err != nil {
		t.Fatal(err)
	}
	if result, err := manager.ScanKOReaderPlugins(nil); err != nil || result.Matched != 2 || result.Added != 1 {
		t.Fatalf("scan after catalog change = %+v, %v", result, err)
	}
	if installed, version := st.IsInstalled("new-catalog-id"); !installed || version != "1.0.0" {
		t.Fatalf("new catalog match = %t, %q", installed, version)
	}
	if installed, _ := st.IsInstalled("storefront-installed"); installed {
		t.Fatal("unmatched record remains after catalog match")
	}
}

func TestScanKOReaderPluginsExtraPathsPersistForScanUpdateAndRemoval(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "reader", Name: "Reader", Version: "2.0.0", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "reader",
	}})
	if err := os.MkdirAll(plugins, 0755); err != nil {
		t.Fatal(err)
	}
	extra := t.TempDir()
	if _, err := manager.ScanKOReaderPlugins([]string{extra, extra, plugins}); err != nil {
		t.Fatal(err)
	}
	writeKOReaderPlugin(t, extra, "reader", `return { version = "1.0.0" }`)
	// A new manager, as on daemon restart, must reuse the reported paths.
	manager = New(st, repo.New(st), "host")
	if result, err := manager.ScanKOReaderPlugins(nil); err != nil || result.Added != 1 || result.Scanned != 1 {
		t.Fatalf("extra path scan = %+v, %v", result, err)
	}
	data := zipContents(t, map[string]string{"reader.koplugin/_meta.lua": `return { version = "2.0.0" }`})
	version, path, err := manager.installKOReaderPlugin(&repo.CatalogEntry{ID: "reader", PluginModule: "reader"}, filepath.Dir(plugins), "reader.koplugin.zip", assetFile(t, data))
	if err != nil || version != "2.0.0" || path != filepath.Join(extra, "reader.koplugin") {
		t.Fatalf("extra path update = %q, %q, %v", version, path, err)
	}
	if _, err := os.Stat(filepath.Join(plugins, "reader.koplugin")); !os.IsNotExist(err) {
		t.Fatalf("update created a duplicate in default directory: %v", err)
	}
	if err := manager.Uninstall("reader", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("plugin remains in extra path after uninstall: %v", err)
	}
	if _, err := manager.ScanKOReaderPlugins([]string{"relative/plugins"}); err == nil {
		t.Fatal("relative path from another process accepted")
	}
	if _, err := manager.ScanKOReaderPlugins([]string{}); err != nil {
		t.Fatal(err)
	}
	dirs, err := manager.koreaderPluginDirs()
	if err != nil || len(dirs) != 1 || dirs[0] != plugins {
		t.Fatalf("directories after clearing extra paths = %v, %v", dirs, err)
	}
}

func TestScanKOReaderPluginsRespectsPackageOperationLock(t *testing.T) {
	manager, st, plugins := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "reader", Platforms: []string{"koreader"}, PluginModule: "reader",
	}})
	writeKOReaderPlugin(t, plugins, "reader", `return { version = "1.0.0" }`)
	if err := st.LockAcquire("operation"); err != nil {
		t.Fatal(err)
	}
	if _, err := manager.ScanKOReaderPlugins(nil); err == nil || !strings.Contains(err.Error(), "operation lock busy") {
		t.Fatalf("scan during package operation = %v", err)
	}
	if installed, _ := st.IsInstalled("reader"); installed {
		t.Fatal("scan changed installed packages while operation was running")
	}
	st.LockRelease("operation")
	if result, err := manager.ScanKOReaderPlugins(nil); err != nil || result.Added != 1 {
		t.Fatalf("scan after package operation = %+v, %v", result, err)
	}
}

func TestScanKOReaderPluginsRejectsUnavailableOrEmptyCatalog(t *testing.T) {
	manager, _, _ := newKOReaderScanner(t, []state.CatalogEntry{{
		ID: "reader", Name: "Reader", Repo: "ZenLabs", Platforms: []string{"koreader"}, PluginModule: "reader",
	}})
	if _, err := manager.ScanKOReaderPlugins(nil); err == nil {
		t.Fatal("scan without a plugins directory succeeded")
	}
	emptyManager, _, plugins := newKOReaderScanner(t, nil)
	writeKOReaderPlugin(t, plugins, "reader", `return { version = "1.0.0" }`)
	if _, err := emptyManager.ScanKOReaderPlugins(nil); err == nil {
		t.Fatal("scan with empty catalog succeeded")
	}
}

func TestKOReaderPluginDirsDeduplicatesRelativeAndAbsolutePaths(t *testing.T) {
	root := t.TempDir()
	plugins := filepath.Join(root, "plugins")
	if err := os.Mkdir(plugins, 0755); err != nil {
		t.Fatal(err)
	}
	t.Chdir(root)
	t.Setenv("ZENPM_KOREADER_DIR", root)
	t.Setenv("ZENPM_KOREADER_ROOT", "")
	t.Setenv("KOREADER_DIR", ".")
	t.Setenv("ZENPM_KOREADER_PLUGIN_DIR", "plugins")

	dirs, err := (&Manager{plat: "ereader"}).koreaderPluginDirs()
	if err != nil {
		t.Fatal(err)
	}
	if len(dirs) != 1 || dirs[0] != plugins {
		t.Fatalf("KOReader plugin directories = %#v, want [%q]", dirs, plugins)
	}
}

func TestUnmanagedKOReaderPatchesListsOnlyUntrackedPatchFiles(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ZenPM")
	root := filepath.Join(t.TempDir(), "koreader")
	patches := filepath.Join(root, "patches")
	t.Setenv("ZENPM_HOME", home)
	t.Setenv("ZENPM_KOREADER_DIR", root)
	if err := os.MkdirAll(patches, 0755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "reader.lua"), nil, 0644); err != nil {
		t.Fatal(err)
	}
	for name := range map[string]bool{
		"managed.lua":           false,
		"unmanaged.lua":         false,
		"disabled.lua.disabled": false,
		"not-a-patch.txt":       false,
	} {
		if err := os.WriteFile(filepath.Join(patches, name), nil, 0644); err != nil {
			t.Fatal(err)
		}
	}

	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.AppendInstalledPatchFile(state.PatchFileEntry{PackageID: "managed", Asset: "managed.lua"}); err != nil {
		t.Fatal(err)
	}
	patchesFound, err := New(st, repo.New(st), "host").UnmanagedKOReaderPatches()
	if err != nil {
		t.Fatal(err)
	}
	if len(patchesFound) != 2 || patchesFound[0].Asset != "disabled.lua" || !patchesFound[0].Disabled || patchesFound[1].Asset != "unmanaged.lua" || patchesFound[1].Disabled {
		t.Fatalf("unmanaged patches = %#v", patchesFound)
	}
}

func newKOReaderScanner(t *testing.T, catalog []state.CatalogEntry) (*Manager, *state.State, string) {
	t.Helper()
	home := filepath.Join(t.TempDir(), "ZenPM")
	plugins := filepath.Join(t.TempDir(), "plugins")
	t.Setenv("ZENPM_HOME", home)
	t.Setenv("ZENPM_KOREADER_PLUGIN_DIR", plugins)
	st, err := state.Init("host")
	if err != nil {
		t.Fatal(err)
	}
	if err := st.WriteCatalog(catalog); err != nil {
		t.Fatal(err)
	}
	return New(st, repo.New(st), "host"), st, plugins
}

func writeKOReaderPlugin(t *testing.T, plugins, name, meta string) string {
	t.Helper()
	path := filepath.Join(plugins, name+".koplugin")
	if err := os.MkdirAll(path, 0755); err != nil {
		t.Fatal(err)
	}
	metaPath := filepath.Join(path, "_meta.lua")
	if err := os.WriteFile(metaPath, []byte(meta), 0644); err != nil {
		t.Fatal(err)
	}
	return metaPath
}

func TestPluginVersionStaysInsidePluginDirectory(t *testing.T) {
	plugins, outside := t.TempDir(), t.TempDir()
	name := "zenpm.koplugin"
	plugin := filepath.Join(plugins, name)
	if err := os.Mkdir(plugin, 0755); err != nil {
		t.Fatal(err)
	}
	for file, content := range map[string]string{
		"VERSION":         "9.9.9",
		"_meta.lua":       `return { version = "9.9.9" }`,
		"BUILD_INFO.json": `{"version":"9.9.9"}`,
	} {
		target := filepath.Join(outside, file)
		if err := os.WriteFile(target, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(target, filepath.Join(plugin, file)); err != nil {
			t.Fatal(err)
		}
	}
	if got, err := koreaderPluginVersion(plugins, name); err != nil || got != "0.0.0" {
		t.Fatalf("version from linked metadata = %q, %v", got, err)
	}
	if err := os.Symlink(outside, filepath.Join(plugins, "linked.koplugin")); err != nil {
		t.Fatal(err)
	}
	if got, err := koreaderPluginVersion(plugins, "linked.koplugin"); err == nil {
		t.Fatalf("read version %q from outside plugin directory", got)
	}
}
