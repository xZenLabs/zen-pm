package pkg

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"image"
	"image/jpeg"
	"image/png"
	"io"
	"io/fs"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/xZenLabs/zen-pm/internal/releases"
	"github.com/xZenLabs/zen-pm/internal/repo"
)

const (
	genericPluginInstaller      = "plugin"
	genericPatchInstaller       = "patch"
	genericFontInstaller        = "font"
	genericIconPackInstaller    = "iconpack"
	genericWallpaperInstaller   = "wallpapers"
	genericScreensaverInstaller = "screensavers"
	maxKOReaderImagePixels      = 12 * 1024 * 1024
)

func validKOReaderPluginName(name string) bool {
	return validKOReaderResourceID(name) &&
		strings.HasSuffix(name, ".koplugin") &&
		strings.TrimSuffix(name, ".koplugin") != ""
}

func validKOReaderPatchFileName(name string) bool {
	name = strings.TrimSpace(name)
	if name == "" || name == "." || name == ".." {
		return false
	}
	if filepath.Base(name) != name {
		return false
	}
	if strings.Contains(name, "/") || strings.Contains(name, "\\") || strings.Contains(name, "..") {
		return false
	}
	if !strings.HasSuffix(strings.ToLower(name), ".lua") {
		return false
	}
	return strings.TrimSuffix(name, ".lua") != ""
}

var chmodInstallStage = chmodOpenedDir

// chmodOpenedDir changes the mode through an open descriptor (fchmod) rather
// than os.Root.Chmod. Since Go 1.26.12, Root.Chmod issues fchmodat2 (Linux
// 6.6), and Android's app seccomp policy kills the process with SIGSYS on that
// syscall instead of returning ENOSYS, so Go's fallback never runs. Opening
// through the Root keeps the lookup confined to it.
func chmodOpenedDir(root *os.Root, name string, mode os.FileMode) error {
	dir, err := root.Open(name)
	if err != nil {
		return err
	}
	defer dir.Close()
	return dir.Chmod(mode)
}

func genericKOReaderInstaller(entry *repo.CatalogEntry) string {
	if !packageHasPlatform(entry, "koreader") {
		return ""
	}
	if isPatchPackage(entry) {
		return genericPatchInstaller
	}
	if IsIconPackPackage(entry) {
		return genericIconPackInstaller
	}
	if isFontPackage(entry) {
		return genericFontInstaller
	}
	if kind := imagePackageKind(entry); kind != "" {
		return kind
	}
	return genericPluginInstaller
}

// nativeKOReaderInstaller handles KOReader packages in-process.
func (m *Manager) nativeKOReaderInstaller(entry *repo.CatalogEntry, override string) string {
	return genericKOReaderInstaller(entry)
}

// fetchedAsset is a package asset downloaded to a temporary file.
type fetchedAsset struct {
	name string
	file *os.File
}

// close removes the temporary file. It accepts a nil asset.
func (a *fetchedAsset) close() {
	if a == nil {
		return
	}
	_ = a.file.Close()
	_ = os.Remove(a.file.Name())
}

// fetchGenericKOReaderAsset downloads the asset a generic KOReader installer
// needs, stopping if ctx is cancelled. The caller closes the result.
func (m *Manager) fetchGenericKOReaderAsset(ctx context.Context, entry *repo.CatalogEntry, override, releaseTag string, directGitHub bool) (*fetchedAsset, error) {
	assetName, assetURL, err := m.resolveInstallAssetURL(ctx, entry, override, releaseTag, directGitHub)
	if err != nil {
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	file, err := os.CreateTemp(m.st.TmpDir, "koreader-asset-*")
	if err != nil {
		return nil, err
	}
	asset := &fetchedAsset{name: assetName, file: file}
	if err := m.repos.FetchPackageFileContext(ctx, entry, assetURL, file); err != nil {
		asset.close()
		return nil, fmt.Errorf("fetch %s: %w", assetURL, err)
	}
	return asset, nil
}

// applyGenericKOReader performs the work of the repository's generic shell
// installers in-process, so it does not depend on curl, wget, or BusyBox.
func (m *Manager) applyGenericKOReader(entry *repo.CatalogEntry, kind string, fetched *fetchedAsset) (string, string, error) {
	if fetched == nil {
		return "", "", fmt.Errorf("install %s: asset was not downloaded", entry.ID)
	}
	assetName, asset := fetched.name, fetched.file
	root, err := m.koreaderRoot()
	if err != nil {
		return "", "", err
	}
	switch kind {
	case genericPluginInstaller:
		version, path, err := m.installKOReaderPlugin(entry, root, assetName, asset)
		return version, path, err
	case genericPatchInstaller:
		path, err := m.installKOReaderPatch(entry, root, assetName, asset)
		return "", path, err
	case genericFontInstaller:
		path, err := m.installKOReaderFont(entry, root, assetName, asset)
		return "", path, err
	case genericIconPackInstaller:
		path, err := m.installKOReaderIconPack(entry, root, assetName, asset)
		return "", path, err
	case genericWallpaperInstaller, genericScreensaverInstaller:
		data, err := os.ReadFile(asset.Name())
		if err != nil {
			return "", "", err
		}
		path, err := installKOReaderImage(root, assetName, data, kind)
		return "", path, err
	default:
		return "", "", fmt.Errorf("unknown generic KOReader installer %q", kind)
	}
}

func (m *Manager) resolveInstallAssetURL(ctx context.Context, entry *repo.CatalogEntry, override, releaseTag string, directGitHub bool) (string, string, error) {
	assetName := m.installAssetName(entry, override)
	assetURL := ""
	if assetName == "" {
		assetName = strings.TrimSpace(entry.SourceAsset)
	}
	if assetName == "" && genericKOReaderInstaller(entry) == genericPluginInstaller {
		assetName = ".koplugin.zip"
	}
	if directGitHub && !isDirectKOReaderAssetPackage(entry) {
		_, asset, err := releases.ResolveGitHubReleaseAssetContext(ctx, entry.Source, releaseTag, assetName)
		if err != nil {
			return "", "", err
		}
		return asset.Name, asset.URL, nil
	}
	if isDirectKOReaderAssetPackage(entry) {
		selected, selectedOK := selectedAsset(entry.Assets, assetName)
		if selectedOK && strings.TrimSpace(selected.URL) != "" {
			assetURL = strings.TrimSpace(selected.URL)
		} else {
			return "", "", fmt.Errorf("package %q requires an explicit asset URL", entry.ID)
		}
	} else if releaseTag == "" {
		selected, selectedOK := selectedAsset(entry.Assets, assetName)
		if selectedOK {
			assetURL = strings.TrimSpace(selected.URL)
		}
	}
	if assetURL == "" && usesSourcePackage(entry) && strings.TrimSpace(releaseTag) != "" && strings.TrimSpace(entry.VersionsURL) != "" {
		items, err := m.repos.FetchVersions(ctx, entry)
		if err != nil {
			return "", "", err
		}
		if _, releaseAsset, err := releases.FindVersionsAsset(items, releaseTag, assetName); err == nil {
			assetName = releaseAsset.Name
			assetURL = releaseAsset.URL
		}
	}
	if assetURL == "" && usesSourcePackage(entry) {
		if strings.TrimSpace(releaseTag) == "" && strings.HasSuffix(strings.ToLower(assetName), ".lua") {
			if repository, ok := releases.GitHubRepository(entry.Source); ok {
				assetURL = "https://raw.githubusercontent.com/" + repository + "/HEAD/" + url.PathEscape(assetName)
			}
		}
		if assetURL == "" {
			assetURL = strings.TrimSpace(entry.SourceURL)
			if assetURL == "" {
				assetURL = strings.TrimSpace(entry.Source)
			}
		}
	}
	if assetURL == "" {
		versionsURL := strings.TrimSpace(entry.VersionsURL)
		if versionsURL == "" {
			return "", "", fmt.Errorf("package %q has no versions metadata", entry.ID)
		}
		items, err := m.repos.FetchVersions(ctx, entry)
		if err != nil {
			return "", "", err
		}
		_, releaseAsset, err := releases.FindVersionsAsset(items, releaseTag, assetName)
		if err != nil {
			return "", "", err
		}
		assetName = releaseAsset.Name
		assetURL = releaseAsset.URL
	}
	return assetName, assetURL, nil
}

func (m *Manager) koreaderRoot() (string, error) {
	for _, root := range koreaderRootCandidates(m.plat) {
		if isKOReaderRoot(root) || isKOReaderPluginRoot(root) {
			return root, nil
		}
	}
	return "", fmt.Errorf("KOReader installation not found")
}

func isKOReaderRoot(root string) bool {
	if root == "" {
		return false
	}
	if _, err := os.Stat(filepath.Join(root, "koreader.sh")); err == nil {
		return true
	}
	_, err := os.Stat(filepath.Join(root, "reader.lua"))
	return err == nil
}

// Some KOReader platforms keep runnable files separately from the user data
// directory, which contains plugins and patches.
func isKOReaderPluginRoot(root string) bool {
	info, err := os.Stat(filepath.Join(root, "plugins"))
	return err == nil && info.IsDir()
}

func koreaderPluginDir(root string) string {
	if path := strings.TrimSpace(os.Getenv("ZENPM_KOREADER_PLUGIN_DIR")); path != "" {
		if filepath.IsAbs(path) {
			return filepath.Clean(path)
		}
		return filepath.Join(root, path)
	}
	return filepath.Join(root, "plugins")
}

func koreaderPatchDir(root string) string {
	if path := strings.TrimSpace(os.Getenv("ZENPM_KOREADER_PATCH_DIR")); path != "" {
		return filepath.Clean(path)
	}
	return filepath.Join(root, "patches")
}

func (m *Manager) installKOReaderPlugin(entry *repo.CatalogEntry, root, assetName string, asset *os.File) (string, string, error) {
	pluginsDir := koreaderPluginDir(root)
	var identityPluginDirs []string
	var existingRoot *koreaderPluginRootMatch
	if len(koreaderPluginModules(entry)) > 0 {
		var err error
		identityPluginDirs, err = m.koreaderPluginDirs(pluginsDir)
		if err != nil {
			return "", "", err
		}
		existingRoot, err = findKOReaderPluginIdentityRoot(entry, identityPluginDirs)
		if err != nil {
			return "", "", err
		}
		if existingRoot != nil {
			pluginsDir = filepath.Dir(existingRoot.path)
		}
	}
	if info, err := os.Stat(pluginsDir); err != nil || !info.IsDir() {
		return "", "", fmt.Errorf("KOReader plugins directory not found at %s", pluginsDir)
	}
	stage, sourceDir, err := m.extractArchive(asset)
	if err != nil {
		return "", "", err
	}
	defer os.RemoveAll(stage)
	sourceDir = pluginArchiveSource(sourceDir)

	name := pluginTrackingName(entry, assetName)
	archiveRoot := filepath.Base(sourceDir)
	if len(koreaderPluginModules(entry)) > 1 {
		module, ok := koreaderPluginModuleForAsset(entry, assetName)
		if !ok {
			return "", "", fmt.Errorf("selected asset %q does not map to a configured plugin identity", assetName)
		}
		expectedRoot := module + ".koplugin"
		if archiveRoot != expectedRoot {
			return "", "", fmt.Errorf("archive root %q does not match selected asset root %q", archiveRoot, expectedRoot)
		}
		if existingRoot != nil && existingRoot.module != module {
			return "", "", fmt.Errorf("selected asset root %q conflicts with existing plugin root %s", expectedRoot, existingRoot.path)
		}
		name = expectedRoot
	} else if strings.HasSuffix(archiveRoot, ".koplugin") {
		name = archiveRoot
	}
	if existingRoot != nil {
		name = filepath.Base(existingRoot.path)
	}
	if !validKOReaderPluginName(name) {
		return "", "", fmt.Errorf("invalid KOReader plugin directory %q", name)
	}
	destination := filepath.Join(pluginsDir, name)
	// A lone module name may only be a guess from the asset name, so the archive
	// root decides the directory. Only aliased packages have a strict identity.
	if len(koreaderPluginModules(entry)) > 1 {
		if err := validateKOReaderPluginIdentityPath(entry, identityPluginDirs, destination); err != nil {
			return "", "", err
		}
	}
	if err := replaceTree(sourceDir, pluginsDir, name); err != nil {
		return "", "", err
	}
	version, _ := koreaderPluginVersion(pluginsDir, name)
	return version, destination, nil
}

func pluginArchiveSource(sourceDir string) string {
	if strings.HasSuffix(filepath.Base(sourceDir), ".koplugin") {
		return sourceDir
	}
	entries, err := os.ReadDir(sourceDir)
	if err != nil {
		return sourceDir
	}
	pluginDir := ""
	for _, entry := range entries {
		if !entry.IsDir() || !strings.HasSuffix(entry.Name(), ".koplugin") {
			continue
		}
		if pluginDir != "" {
			return sourceDir
		}
		pluginDir = filepath.Join(sourceDir, entry.Name())
	}
	if pluginDir != "" {
		return pluginDir
	}
	return sourceDir
}

func (m *Manager) installKOReaderPatch(entry *repo.CatalogEntry, root, assetName string, asset *os.File) (string, error) {
	if !validKOReaderResourceID(entry.ID) {
		return "", fmt.Errorf("invalid KOReader patch package %q", entry.ID)
	}
	patchesDir := koreaderPatchDir(root)
	if err := os.MkdirAll(patchesDir, 0755); err != nil {
		return "", fmt.Errorf("create KOReader patches directory: %w", err)
	}
	if strings.HasSuffix(strings.ToLower(assetName), ".lua") {
		name := strings.TrimSpace(assetName)
		if !validKOReaderPatchFileName(name) {
			return "", fmt.Errorf("invalid KOReader patch file name %q", assetName)
		}
		path := filepath.Join(patchesDir, name)
		if _, err := asset.Seek(0, io.SeekStart); err != nil {
			return "", err
		}
		patchesRoot, err := os.OpenRoot(patchesDir)
		if err != nil {
			return "", fmt.Errorf("open KOReader patches directory: %w", err)
		}
		defer patchesRoot.Close()
		output, err := patchesRoot.OpenFile(assetName, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0644)
		if err != nil {
			return "", fmt.Errorf("write patch %s: %w", path, err)
		}
		_, err = io.Copy(output, asset)
		if closeErr := output.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			return "", fmt.Errorf("write patch %s: %w", path, err)
		}
		return path, nil
	}

	stage, sourceDir, err := m.extractArchive(asset)
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(stage)
	destination := filepath.Join(patchesDir, entry.ID)
	if err := replaceTree(sourceDir, patchesDir, entry.ID); err != nil {
		return "", err
	}
	return destination, nil
}

func (m *Manager) installKOReaderFont(entry *repo.CatalogEntry, root, assetName string, asset *os.File) (string, error) {
	if !strings.HasSuffix(strings.ToLower(assetName), ".zip") {
		return "", fmt.Errorf("font asset %q must be a ZIP archive", assetName)
	}
	if !validKOReaderResourceID(entry.ID) {
		return "", fmt.Errorf("invalid font package %q", entry.ID)
	}
	fontsDir := filepath.Join(root, "fonts")
	if err := os.MkdirAll(fontsDir, 0755); err != nil {
		return "", fmt.Errorf("create KOReader fonts directory: %w", err)
	}
	stage, sourceDir, err := m.extractArchive(asset)
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(stage)

	directory := filepath.Base(sourceDir)
	if sourceDir == stage {
		directory = entry.ID
	}
	if directory == "." || directory == "" || filepath.Base(directory) != directory {
		return "", fmt.Errorf("invalid font directory %q", directory)
	}
	destination := filepath.Join(fontsDir, directory)
	if !pathWithinRoot(root, destination) {
		return "", fmt.Errorf("invalid KOReader font path %q", destination)
	}
	if err := replaceTree(sourceDir, fontsDir, directory); err != nil {
		return "", fmt.Errorf("install font directory: %w", err)
	}
	return destination, nil
}

func installKOReaderImage(root, assetName string, data []byte, kind string) (string, error) {
	assetName = strings.TrimSpace(assetName)
	if assetName == "" ||
		filepath.Base(assetName) != assetName ||
		strings.Contains(assetName, "..") ||
		strings.ContainsAny(assetName, `/\`) {
		return "", fmt.Errorf("invalid %s asset %q", strings.TrimSuffix(kind, "s"), assetName)
	}
	config, format, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil {
		return "", fmt.Errorf("decode %s asset %q: %w", strings.TrimSuffix(kind, "s"), assetName, err)
	}
	if config.Width < 1 || config.Height < 1 || int64(config.Width)*int64(config.Height) > maxKOReaderImagePixels {
		return "", fmt.Errorf("unsafe image dimensions %dx%d", config.Width, config.Height)
	}
	extension := strings.ToLower(filepath.Ext(assetName))
	if extension == "" {
		switch format {
		case "jpeg":
			extension = ".jpg"
		case "png":
			extension = ".png"
		}
		assetName += extension
	}
	validFormat := extension == ".jpg" && format == "jpeg"
	formats := "JPG"
	if kind == genericScreensaverInstaller {
		validFormat = validFormat || extension == ".png" && format == "png"
		formats = "JPG or PNG"
	}
	if !validFormat {
		return "", fmt.Errorf("%s asset %q must be a %s image", strings.TrimSuffix(kind, "s"), assetName, formats)
	}
	decoded, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return "", fmt.Errorf("decode %s asset %q: %w", strings.TrimSuffix(kind, "s"), assetName, err)
	}
	var clean bytes.Buffer
	if extension == ".jpg" {
		err = jpeg.Encode(&clean, decoded, &jpeg.Options{Quality: 90})
	} else {
		err = png.Encode(&clean, decoded)
	}
	if err != nil {
		return "", fmt.Errorf("encode %s asset %q: %w", strings.TrimSuffix(kind, "s"), assetName, err)
	}
	data = clean.Bytes()
	directory := filepath.Join(root, "resources", kind)
	if err := os.MkdirAll(directory, 0755); err != nil {
		return "", fmt.Errorf("create KOReader %s directory: %w", kind, err)
	}
	destination := filepath.Join(directory, assetName)
	temporary, err := os.CreateTemp(directory, ".zenpm-image-*")
	if err != nil {
		return "", fmt.Errorf("write KOReader %s: %w", strings.TrimSuffix(kind, "s"), err)
	}
	temporaryPath := temporary.Name()
	defer os.Remove(temporaryPath)
	_, err = temporary.Write(data)
	if closeErr := temporary.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(temporaryPath, destination)
	}
	if err != nil {
		return "", fmt.Errorf("write KOReader %s: %w", strings.TrimSuffix(kind, "s"), err)
	}
	return destination, nil
}

func (m *Manager) uninstallGenericKOReader(entry *repo.CatalogEntry, asset, kind string) error {
	root, err := m.koreaderRoot()
	if err != nil {
		return err
	}
	switch kind {
	case genericPluginInstaller:
		if len(koreaderPluginModules(entry)) > 0 {
			return m.removeResolvedKOReaderPlugin(entry)
		}
		return removeKOReaderPlugin(root, pluginTrackingName(entry, asset))
	case genericPatchInstaller:
		path, err := m.installedPatchPath(entry.ID, asset)
		if err != nil {
			return err
		}
		return removeKOReaderPatch(root, entry.ID, asset, path)
	case genericIconPackInstaller:
		path, err := m.installedPatchPath(entry.ID, asset)
		if err != nil {
			return err
		}
		return removeKOReaderIconPack(root, path)
	case genericFontInstaller:
		path, err := m.installedPackagePath(entry.ID)
		if err != nil {
			return err
		}
		return removeKOReaderFont(root, entry.ID, path)
	case genericWallpaperInstaller, genericScreensaverInstaller:
		path, err := m.installedPackagePath(entry.ID)
		if err != nil {
			return err
		}
		return removeKOReaderImage(root, path, kind)
	default:
		return fmt.Errorf("unknown generic KOReader installer %q", kind)
	}
}

func removeKOReaderImage(root, path, kind string) error {
	directory := filepath.Join(root, "resources", kind)
	path = filepath.Clean(path)
	if filepath.Dir(path) != directory || !pathWithinRoot(directory, path) {
		return fmt.Errorf("invalid tracked KOReader %s path %q", strings.TrimSuffix(kind, "s"), path)
	}
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("remove KOReader %s %s: %w", strings.TrimSuffix(kind, "s"), path, err)
	}
	return nil
}

func (m *Manager) installedPackagePath(id string) (string, error) {
	installed, err := m.st.ReadInstalled()
	if err != nil {
		return "", err
	}
	for _, entry := range installed {
		if entry.ID == id {
			return entry.InstallPath, nil
		}
	}
	return "", nil
}

func (m *Manager) installedPatchPath(id, asset string) (string, error) {
	installed, err := m.st.ReadInstalledPatchFiles()
	if err != nil {
		return "", err
	}
	for _, entry := range installed {
		if entry.PackageID == id && entry.Asset == asset {
			return entry.InstallPath, nil
		}
	}
	return "", nil
}

func removeKOReaderFont(root, id, fontDir string) error {
	if !validKOReaderResourceID(id) {
		return fmt.Errorf("invalid KOReader font package %q", id)
	}
	if fontDir == "" {
		var err error
		fontDir, err = legacyKOReaderFontPath(root, id)
		if err != nil {
			return err
		}
	}
	if fontDir != "" {
		fontsDir := filepath.Join(root, "fonts")
		fontDir = filepath.Clean(fontDir)
		if filepath.Dir(fontDir) != fontsDir || !pathWithinRoot(fontsDir, fontDir) {
			return fmt.Errorf("invalid tracked KOReader font directory %q", fontDir)
		}
		if err := os.RemoveAll(fontDir); err != nil {
			return fmt.Errorf("remove KOReader font directory %s: %w", fontDir, err)
		}
	}
	return removeLegacyKOReaderFontTracking(root, id)
}

func removeKOReaderPlugin(root, name string) error {
	pluginsDir := koreaderPluginDir(root)
	if !validKOReaderPluginName(name) {
		return fmt.Errorf("invalid KOReader plugin name %q", name)
	}
	return removeKOReaderPluginPath(pluginsDir, name)
}

func (m *Manager) removeTrackedKOReaderPlugin(pluginPath string) error {
	pluginPath = filepath.Clean(pluginPath)
	if !strings.HasSuffix(filepath.Base(pluginPath), ".koplugin") {
		return fmt.Errorf("invalid tracked KOReader plugin path %q", pluginPath)
	}
	pluginDirs, err := m.koreaderPluginDirs()
	if err != nil {
		return err
	}
	if err := validateKOReaderPluginParent(pluginDirs, pluginPath); err != nil {
		return err
	}
	return removeKOReaderPluginPath(filepath.Dir(pluginPath), filepath.Base(pluginPath))
}

func validateKOReaderPluginParent(pluginDirs []string, pluginPath string) error {
	for _, pluginDir := range pluginDirs {
		if filepath.Clean(filepath.Dir(pluginPath)) == filepath.Clean(pluginDir) {
			return nil
		}
	}
	return fmt.Errorf("tracked KOReader plugin path is outside the plugins directories: %q", pluginPath)
}

func (m *Manager) removeResolvedKOReaderPlugin(entry *repo.CatalogEntry) error {
	pluginDirs, err := m.koreaderPluginDirs()
	if err != nil {
		return err
	}
	trackedPath, err := m.installedPackagePath(entry.ID)
	if err != nil {
		return err
	}
	trackedPath = strings.TrimSpace(trackedPath)
	if trackedPath != "" && len(koreaderPluginModules(entry)) > 1 {
		if err := validateKOReaderPluginIdentityPath(entry, pluginDirs, trackedPath); err != nil {
			return err
		}
	} else if trackedPath != "" {
		// A lone module name may only be a guess, so the recorded path wins.
		if err := validateKOReaderPluginParent(pluginDirs, trackedPath); err != nil {
			return err
		}
		if _, err := os.Lstat(trackedPath); !os.IsNotExist(err) {
			return m.removeTrackedKOReaderPlugin(trackedPath)
		}
	}
	found, err := findKOReaderPluginIdentityRoot(entry, pluginDirs)
	if err != nil {
		return err
	}
	if found == nil {
		return nil
	}
	return removeKOReaderPluginPath(filepath.Dir(found.path), filepath.Base(found.path))
}

func removeKOReaderPluginPath(directory, name string) error {
	// An older installer could leave a tracked directory named just ".koplugin".
	if name != ".koplugin" && !validKOReaderPluginName(name) {
		return fmt.Errorf("invalid KOReader plugin name %q", name)
	}
	root, err := os.OpenRoot(directory)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	defer root.Close()
	info, err := root.Lstat(name)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("inspect KOReader plugin %s: %w", name, err)
	}
	if !info.IsDir() && info.Mode()&os.ModeSymlink == 0 {
		return fmt.Errorf("KOReader plugin path conflict at %s", name)
	}
	// RemoveAll unlinks a symlink without removing its target.
	if err := root.RemoveAll(name); err != nil {
		return fmt.Errorf("remove KOReader plugin %s: %w", name, err)
	}
	return nil
}

func removeKOReaderPatch(root, id, asset, patchPath string) error {
	if !validKOReaderResourceID(id) {
		return fmt.Errorf("invalid KOReader patch package %q", id)
	}
	asset = filepath.Base(strings.TrimSpace(asset))
	if !filepath.IsLocal(asset) || filepath.Base(asset) != asset {
		return fmt.Errorf("KOReader patch asset is required")
	}
	if patchPath == "" {
		var err error
		patchPath, err = legacyKOReaderPatchPath(root, id, asset)
		if err != nil {
			return err
		}
	}
	if patchPath != "" {
		patchesDir := koreaderPatchDir(root)
		patchPath = filepath.Clean(patchPath)
		if filepath.Dir(patchPath) != filepath.Clean(patchesDir) || !pathWithinRoot(patchesDir, patchPath) {
			return fmt.Errorf("invalid tracked KOReader patch path %q", patchPath)
		}
		if err := os.RemoveAll(patchPath); err != nil {
			return fmt.Errorf("remove KOReader patch %s: %w", patchPath, err)
		}
		if strings.HasSuffix(strings.ToLower(asset), ".lua") {
			if err := os.Remove(patchPath + ".disabled"); err != nil && !os.IsNotExist(err) {
				return fmt.Errorf("remove disabled KOReader patch %s: %w", patchPath, err)
			}
		}
	} else {
		for _, name := range []string{asset, asset + ".disabled"} {
			path := filepath.Join(koreaderPatchDir(root), name)
			if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
				return fmt.Errorf("remove KOReader patch %s: %w", path, err)
			}
		}
	}
	return removeLegacyKOReaderPatchTracking(root, id, asset)
}

func legacyKOReaderFontPath(root, id string) (string, error) {
	tracking := filepath.Join(root, ".zenpm-fonts", filepath.Base(id))
	return legacyTrackingValue(tracking, "font_dir")
}

func legacyKOReaderPatchPath(root, id, asset string) (string, error) {
	for _, name := range legacyPatchTrackingNames(id, asset) {
		tracking := filepath.Join(root, ".zenpm-patches", name)
		for _, key := range []string{"patch_dir", "patch_file"} {
			path, err := legacyTrackingValue(tracking, key)
			if err != nil && !os.IsNotExist(err) {
				return "", err
			}
			if path != "" {
				return path, nil
			}
		}
	}
	return "", nil
}

func legacyPatchTrackingNames(id, asset string) []string {
	names := []string{asset}
	if id != "" && id != asset {
		names = append(names, id)
	}
	return names
}

func removeLegacyKOReaderFontTracking(root, id string) error {
	tracking := filepath.Join(root, ".zenpm-fonts", filepath.Base(id))
	if err := os.Remove(tracking); err != nil && !os.IsNotExist(err) {
		return err
	}
	return removeEmptyDir(filepath.Dir(tracking))
}

func removeLegacyKOReaderPatchTracking(root, id, asset string) error {
	trackingDir := filepath.Join(root, ".zenpm-patches")
	for _, name := range legacyPatchTrackingNames(id, asset) {
		if err := os.Remove(filepath.Join(trackingDir, name)); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return removeEmptyDir(trackingDir)
}

func legacyTrackingValue(path, key string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	prefix := key + "="
	for _, line := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(line, prefix) {
			return strings.TrimSpace(strings.TrimPrefix(line, prefix)), nil
		}
	}
	return "", nil
}

func removeEmptyDir(path string) error {
	if err := os.Remove(path); err != nil && !os.IsNotExist(err) && !os.IsExist(err) {
		return err
	}
	return nil
}

func (m *Manager) migrateLegacyKOReaderTracking() error {
	if m.st == nil {
		return nil
	}
	root, err := m.koreaderRoot()
	if err != nil {
		return nil
	}
	if err := os.RemoveAll(filepath.Join(root, ".zenpm-plugins")); err != nil {
		return err
	}
	installed, err := m.st.ReadInstalled()
	if err != nil {
		return err
	}
	for _, entry := range installed {
		if entry.InstallPath != "" || !validKOReaderResourceID(entry.ID) {
			continue
		}
		path, err := legacyKOReaderFontPath(root, entry.ID)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return err
		}
		if path == "" {
			continue
		}
		path = filepath.Clean(path)
		fontsDir := filepath.Join(root, "fonts")
		if filepath.Dir(path) != fontsDir || !pathWithinRoot(fontsDir, path) {
			continue
		}
		entry.InstallPath = path
		if err := m.st.AppendInstalled(entry); err != nil {
			return err
		}
		if err := removeLegacyKOReaderFontTracking(root, entry.ID); err != nil {
			return err
		}
	}

	patches, err := m.st.ReadInstalledPatchFiles()
	if err != nil {
		return err
	}
	for _, entry := range patches {
		if entry.InstallPath != "" || !validKOReaderResourceID(entry.PackageID) || !validKOReaderResourceID(entry.Asset) {
			continue
		}
		path, err := legacyKOReaderPatchPath(root, entry.PackageID, entry.Asset)
		if err != nil {
			return err
		}
		if path == "" {
			continue
		}
		patchesDir := koreaderPatchDir(root)
		path = filepath.Clean(path)
		if filepath.Dir(path) != filepath.Clean(patchesDir) || !pathWithinRoot(patchesDir, path) {
			continue
		}
		entry.InstallPath = path
		if err := m.st.AppendInstalledPatchFile(entry); err != nil {
			return err
		}
		if err := removeLegacyKOReaderPatchTracking(root, entry.PackageID, entry.Asset); err != nil {
			return err
		}
	}
	return nil
}

func pathWithinRoot(root, path string) bool {
	rel, err := filepath.Rel(root, path)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func validKOReaderResourceID(id string) bool {
	return id != "." && filepath.IsLocal(id) && filepath.Base(id) == id && !strings.ContainsAny(id, "\\\x00")
}

func pluginTrackingName(entry *repo.CatalogEntry, assetName string) string {
	name := strings.TrimSuffix(filepath.Base(assetName), ".zip")
	if !validKOReaderPluginName(name) {
		name = strings.TrimSpace(entry.PluginModule)
		if name == "" {
			name = strings.TrimSpace(entry.ID)
		}
		name = strings.TrimSuffix(name, ".zip")
		if name == "" {
			return ""
		}
		if !strings.HasSuffix(name, ".koplugin") {
			name += ".koplugin"
		}
	}
	return name
}

func (m *Manager) extractArchive(asset *os.File) (string, string, error) {
	stage, err := os.MkdirTemp(m.st.TmpDir, "koreader-install-*")
	if err != nil {
		return "", "", fmt.Errorf("create extraction directory: %w", err)
	}
	if err := extractZip(asset, stage); err != nil {
		os.RemoveAll(stage)
		return "", "", err
	}
	entries, err := os.ReadDir(stage)
	if err != nil {
		os.RemoveAll(stage)
		return "", "", err
	}
	if len(entries) == 1 && entries[0].IsDir() {
		return stage, filepath.Join(stage, entries[0].Name()), nil
	}
	return stage, stage, nil
}

func extractZip(asset *os.File, destination string) error {
	info, err := asset.Stat()
	if err != nil {
		return err
	}
	reader, err := zip.NewReader(asset, info.Size())
	if err != nil {
		return fmt.Errorf("read ZIP archive: %w", err)
	}
	root, err := os.OpenRoot(destination)
	if err != nil {
		return err
	}
	defer root.Close()
	for _, file := range reader.File {
		// Checked before the name decides the entry is a directory, so a
		// symlink named with a trailing separator is still rejected.
		if file.Mode()&fs.ModeSymlink != 0 {
			return fmt.Errorf("ZIP contains unsupported symlink %q", file.Name)
		}
		entryName := file.Name
		// Archives made by Windows tools (e.g. PowerShell's Compress-Archive)
		// use backslash separators and mark directories only by a trailing
		// backslash. Elsewhere a backslash is a filename character. Normalize
		// before validating so "..\" is still rejected.
		if zipEntryFromWindows(file) {
			entryName = strings.ReplaceAll(entryName, `\`, "/")
		}
		entryName = strings.TrimPrefix(entryName, "./")
		isDir := file.FileInfo().IsDir() || strings.HasSuffix(entryName, "/")
		if isDir {
			entryName = strings.TrimSuffix(entryName, "/")
		}
		name, err := filepath.Localize(entryName)
		if err != nil {
			return fmt.Errorf("ZIP contains unsafe path %q: %w", file.Name, err)
		}
		if isDir {
			if err := root.MkdirAll(name, 0755); err != nil {
				return err
			}
			continue
		}
		if err := root.MkdirAll(filepath.Dir(name), 0755); err != nil {
			return err
		}
		input, err := file.Open()
		if err != nil {
			return err
		}
		mode := file.Mode().Perm()
		if mode == 0 {
			mode = 0644
		}
		output, err := root.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, mode)
		if err == nil {
			_, err = io.Copy(output, input)
			closeErr := output.Close()
			if err == nil {
				err = closeErr
			}
		}
		input.Close()
		if err != nil {
			return err
		}
	}
	return nil
}

// zipEntryFromWindows reports whether the entry's "version made by" host is a
// Windows filesystem, where a backslash in its name is a path separator.
// .NET's ZipArchive, behind PowerShell's Compress-Archive, writes host 0 on
// Windows and 3 (Unix) elsewhere. Info-ZIP writes 11 for NTFS.
func zipEntryFromWindows(file *zip.File) bool {
	switch file.CreatorVersion >> 8 {
	case 0, 10, 11, 14: // MS-DOS/FAT, NTFS (PKWARE), NTFS (Info-ZIP), VFAT
		return true
	}
	return false
}

const (
	installStagePrefix = ".zenpm-install-"
	// installStageMarker is a file replaceTree keeps inside every stage. The
	// sweep removes only directories that hold it, so a package directory
	// that happens to have a stage-shaped name is kept.
	installStageMarker = ".zenpm-install-stage"
	// installStagePayload is the stage subdirectory that holds the package
	// files and is published, so no package entry, not even one named like
	// the marker, shares a directory with the marker.
	installStagePayload = "payload"
	// rand.Text returns 26 characters of the standard base32 alphabet.
	installStageSuffixLen = 26
	// A stage must also be unlocked before it is removed; the age covers the
	// moment between creating a stage and locking it.
	staleInstallStageAge = 10 * time.Minute
)

// removeStaleInstallStages deletes stage directories left by an install that
// was killed before its deferred cleanup ran, as ZenPM 1.8.0 was on Android.
// Only directories holding the stage marker are removed, and a stage whose
// lock a live install holds is kept, however old. Backups are kept: a crash
// between the two renames leaves the previous version only there.
func removeStaleInstallStages(root *os.Root) {
	dir, err := root.Open(".")
	if err != nil {
		return
	}
	entries, err := dir.ReadDir(-1)
	dir.Close()
	if err != nil {
		return
	}
	for _, entry := range entries {
		name := entry.Name()
		if !entry.IsDir() || !isInstallStageName(name) {
			continue
		}
		info, err := entry.Info()
		if err != nil || time.Since(info.ModTime()) <= staleInstallStageAge {
			continue
		}
		if isMarkedInstallStage(root, name) && !installStageOwned(root, name) {
			_ = root.RemoveAll(name)
		}
	}
}

// isMarkedInstallStage reports whether the directory holds the regular marker
// file replaceTree writes into every stage.
func isMarkedInstallStage(root *os.Root, name string) bool {
	info, err := root.Lstat(filepath.Join(name, installStageMarker))
	return err == nil && info.Mode().IsRegular()
}

// isInstallStageName reports whether name has the exact shape replaceTree
// gives a stage: the prefix and a rand.Text suffix. Anything else, including
// a package directory an older version installed under the prefix, is kept.
func isInstallStageName(name string) bool {
	suffix, ok := strings.CutPrefix(name, installStagePrefix)
	if !ok || len(suffix) != installStageSuffixLen {
		return false
	}
	for _, c := range suffix {
		if (c < 'A' || c > 'Z') && (c < '2' || c > '7') {
			return false
		}
	}
	return true
}

// isReservedInstallName reports whether name has the shape of a stage or of a
// stage backup. Other names under the prefix, such as a font directory an
// older version installed as .zenpm-install-MyFont, can still be replaced.
func isReservedInstallName(name string) bool {
	return isInstallStageName(name) || isInstallStageName(strings.TrimSuffix(name, ".backup"))
}

// Keep the parent separate from the package-provided name. All changes,
// including rollback, are relative to the same open directory.
func replaceTree(source, directory, name string) error {
	if !validKOReaderResourceID(name) {
		return fmt.Errorf("invalid install directory name %q", name)
	}
	// Stage-shaped names are reserved, so stale-stage cleanup cannot reach an
	// installed package.
	if isReservedInstallName(name) {
		return fmt.Errorf("install directory name %q is reserved for install stages", name)
	}
	root, err := os.OpenRoot(directory)
	if err != nil {
		return err
	}
	defer root.Close()
	removeStaleInstallStages(root)
	stage := installStagePrefix + rand.Text()
	if err := root.Mkdir(stage, 0700); err != nil {
		return err
	}
	defer root.RemoveAll(stage)
	// Runs before the RemoveAll above.
	defer claimInstallStage(root, stage)()
	if err := root.WriteFile(filepath.Join(stage, installStageMarker), nil, 0644); err != nil {
		return err
	}
	payload := filepath.Join(stage, installStagePayload)
	if err := root.Mkdir(payload, 0755); err != nil {
		return err
	}
	// PocketBook's storage mount does not support changing Unix mode bits.
	if err := chmodInstallStage(root, payload, 0755); err != nil && !errors.Is(err, fs.ErrPermission) {
		return err
	}
	if err := copyTree(source, root, payload); err != nil {
		return err
	}

	backup := stage + ".backup"
	hadDestination := false
	if err := root.Rename(name, backup); err != nil {
		if !os.IsNotExist(err) {
			return err
		}
	} else {
		hadDestination = true
	}
	if err := root.Rename(payload, name); err != nil {
		if hadDestination {
			if restoreErr := root.Rename(backup, name); restoreErr != nil {
				return fmt.Errorf("replace tree: %v; restore previous tree: %w", err, restoreErr)
			}
		}
		return err
	}
	if hadDestination {
		_ = root.RemoveAll(backup)
	}
	return nil
}

func copyTree(source string, parent *os.Root, stage string) error {
	destination, err := parent.OpenRoot(stage)
	if err != nil {
		return err
	}
	defer destination.Close()
	return filepath.WalkDir(source, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}

		rel, err := filepath.Rel(source, path)
		if err != nil {
			return err
		}

		// Omit archive metadata before publishing the new tree.
		if rel == "__MACOSX" {
			if entry.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if entry.IsDir() {
			return destination.MkdirAll(rel, 0755)
		}
		if !entry.Type().IsRegular() {
			return fmt.Errorf("unsupported install file %q", rel)
		}

		info, err := entry.Info()
		if err != nil {
			return err
		}

		input, err := os.Open(path)
		if err != nil {
			return err
		}
		defer input.Close()

		output, err := destination.OpenFile(
			rel,
			os.O_CREATE|os.O_EXCL|os.O_WRONLY,
			info.Mode().Perm(),
		)
		if err != nil {
			return err
		}

		_, copyErr := io.Copy(output, input)
		closeErr := output.Close()

		if copyErr != nil {
			return copyErr
		}

		return closeErr
	})
}
