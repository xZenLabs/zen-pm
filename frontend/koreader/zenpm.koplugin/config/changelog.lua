-- Post-update "What's New" bullet lists, keyed by version string.
-- Add an entry for each release with noteworthy changes.
-- Omit a version to show no changelog on that update.
--
-- Example:
-- ["0.1.0"] = {
--     "New feature added",
--     "Bug fix for ...",
-- },

return {
    ["1.0.0"] = {
        "Initial release"
    },
    ["1.1.0"] = {
        "Add release notes",
        "Add filter for installed packages",
        "Scroll featured image up when scrolling package descriptions",
        "Bug fixes"
    },
    ["1.1.1"] = {
        "Fix potential backend port conflict",
        "Fix README not loading sometimes",
        "Fuzzy match assets that aren't exactly the same from release -> prerelease",
        "Better tab styling"
    },
    ["1.1.2"] = {
        "Fix incorrectly matched preinstalled plugin",
    },
    ["1.2.0"] = {
        "Migrate from HTTP server to UDS for all systems",
        "README performance + layout improvements",
        "Add non-touch support",
        "Add option to ignore updates for package",
        "Add re-open ZenPM on reboot option",
        "Remove confirmation for enable/disable",
        "Fix clear search term",
        "Fix ZenPM package in Queue",
        "Fix false unknown plugin matching",
        "Fix duplicate unknown and known entries for prev installed items",
        "Android performance improvements",
    },
    ["1.3.0"] = {
        "Add Changes tab",
        "Add simple mode",
    },
    ["1.3.1"] = {
        "Boox bug fixes",
        "Minor bug fixes"
    },
    ["1.4.0"] = {
        "ZenOS migration",
        "Update icon",
        "Fix false plugin upgrade failure notices after Android backend interruptions",
    },
    ["1.4.1"] = {
        "Fix an edge case on android where backend can close while a package is updating",
        "Fix android permissions"
    },
    ["1.4.2"] = {
        "Disable Kindle scriptlets and Kindleforge by default (enable via settings)",
        "Use stable koreader location for kpm installs",
    },
    ["1.5.0"] = {
        "Add/remove new KOReader plugins to the ZenOS Launcher automatically",
        "Add auto selection for ZenFM",
        "Update ZenFM's Android companion APK alongside the plugin",
        "Better arch selection",
        "Improve README url/image handling"
    },
    ["1.6.0"] = {
        "Add wallpapers/screensavers sections from ReaderBackdrop",
        "Set & configure screensaver/wallpaper directly from ZenPM",
        "Add status bar from ZenOS",
        "Fix absolute vs relative plugin path on some devices",
        "Update settings layout",
        "Merge Changes tab into Discover",
        "Add alpha support",
        "Allow using Github token and direct requests",
        "Bug fixes",
        "Performance improvements"
    },
    ["1.6.1"] = {
        "Fix a bug matching version to GH tag in direct to github fetch",
        "Update top menu tap zone",
        "Better wifi edge case handling (no IP/no DNS)",
        "Bug fixes"
    },
    ["1.7.0"] = {
        "Add support for Zen Icon Packs",
        "Update screensaver tags and categories sections",
        "Add sort by date to screensavers",
        "Add ZenOS button feedback + accent colors"
    },
    ["1.7.1"] = {
        "Fix categories centering"
    },
    ["1.7.2"] = {
        "Round button feedback",
        "Show all stable + beta release notes on betas",
        "Fix icon pack installed name",
    },
    ["1.7.3"] = {
        "Better DNS error handling",
        "Show updates on folders (icons/wallpapers)"
    },
    ["1.7.4"] = {
        "Fix blank update count badge for 10+ updates on high-res screens",
        "ReaderBackdrop is no longer added by default, and is removed from existing installs that got it automatically",
        "Wallpapers and Screensavers are temporarily unavailable",
        "Replace Nerd Font glyphs with Material Design icons that ZenOS icon packs can theme",
        "Bug fixes"
    },
    ["1.7.5"] = {
        "Update wallpapers/screensavers api"
    },
    ["1.8.0"] = {
        "Updates for ZenOS v5",
        "Installs run in the background with a progress banner showing download progress",
        "Actions started while the queue runs join the queue",
        "Cancel the current action or the rest of the queue",
        "Faster uninstalls",
        "Fix: slow changelogs",
        "Say why a README or release notes could not load",
        "Keep ZenPM responsive during repository refreshes and show which sources could not load",
        "ZenPM updates and reinstalls download in the background and show progress in the banner",
        "Start update downloads without a separate probe and retry timeouts",
        "Limit memory used by bug report logs and show where to report submission errors",
        "Fix: plugins failing to install when the zip name doesn't match the plugin folder, e.g. Paperdots",
    },
    ["1.8.1"] = {
        "Fix: installs and updates failing on Android because the ZenPM companion crashed",
        "Remove leftover temporary folders that failed installs left in the plugins folder",
        "Fix: queuing a disabled plugin for uninstall loaded it, e.g. Aire",
    },
    ["1.8.2"] = {
        "Performance improvements"
    },
}
