# Repository Manifest Contract (v1)

ZenPM repositories are static-hostable and expose a package manifest.

## Required files

- `manifest.json` - canonical metadata and tooling source.

## manifest.json

`manifest.json` must include:

- `schema_version` (string)
- `repo` (object): repository metadata.
- `packages` (array[object]): package summary entries.

Example:

```json
{
  "schema_version": "1",
  "repo": {
    "id": "zenpm-default",
    "name": "ZenPM Repository",
    "url": "https://example.invalid/zenpm/default",
    "icon_url": "assets/repo-icon.svg"
  },
  "packages": [
    {
      "id": "koreader-kindle",
      "name": "KOReader (Kindle)",
      "version": "2026.03.0",
      "category": "utility",
      "platforms": ["kindle", "koreader"],
      "incompatible_platforms": ["android", "host"],
      "featured": true,
      "featured_order": 10,
      "featured_image": "packages/koreader-kindle/featured.png",
      "published_at": "2026-03-01T12:00:00Z",
      "source": "https://github.com/koreader/koreader",
      "readme_url": "packages/koreader-kindle/README.md",
      "versions_url": "packages/koreader-kindle/versions.json",
      "dependencies": ["kual"],
      "conflicts": ["zen-ui"],
      "install_url": "packages/koreader-kindle/scripts/install.sh",
      "uninstall_url": "packages/koreader-kindle/scripts/uninstall.sh",
      "size": ""
    }
  ]
}
```

`versions_url` points to a JSON object with a `releases` array. Each release
contains `tag_name`, optional `name` and `prerelease`, plus `assets` with
`name`, `url`, optional `size`, and optional `digest`. For packages with
`source_type: "source"`, these assets may be generated source archives such as
GitHub's `zipball` URLs. When a source package has no releases with usable
assets, installation falls back to the package's current `source_url`. Other
packages treat a missing, empty, or not-found versions file as an empty version
history.

`platforms` are required compatibility capabilities, not alternatives. For
example, `["kindle", "koreader"]` is shown only when both Kindle and KOReader
compatibility are present.

`incompatible_platforms` excludes a package when any listed capability is
present on the device.

`conflicts` lists package IDs that should not be used together. Clients must
warn before installation but may allow the user to continue.

`published_at` is an optional UTC ISO-8601 timestamp used to sort newly
published packages on the Discover page.

`prerelease_version` is the newest non-alpha prerelease. `alpha_version` is
the newest ZenOS alpha prerelease and is ignored for other package IDs.

## Merge and precedence behavior

Package `icon_url` is package-specific. When it is omitted, clients should fall
back to `repo.icon_url`; if that is omitted too, clients may fall back to the
repository favicon.

When multiple repositories define the same package id:

- Lower numeric repository priority wins.
- If priority is equal, first repository in sorted order wins.

## Trust policy notes

v1 allows unsigned repositories with warnings.

Future modes:

- warn: allow unsigned with warnings.
- strict: require valid signatures.
- off: skip verification (development only).

## Opting into a self-hosted HTTPS feed on a LAN

By default ZenPM refuses connections to private repository addresses, even
when the URL has a public DNS name. A device owner can pin **one** static
ZenPM feed by creating `lan-repository.json` in `ZENPM_HOME` (for KOReader,
`settings/ZenPM/` under its data directory). For example:

```json
{
  "url": "https://books.example.org/zenpm/",
  "ip": "192.168.1.20"
}
```

Restart the backend, then add the same URL under **Sources → Add Source**
and refresh. The frontend must be able to resolve the name when detecting
the source. Use a stable address and a TLS certificate the device trusts
for that hostname. To revoke the pin, delete the file and restart the
backend. An absent or invalid file grants no LAN access.

- Refresh after enabling the pin or changing the source URL or trust setting.
  Cached packages from an earlier source cannot inherit the pin by name.
  Unpinned versions indexes follow the public repository address checks.
- The pin grants access to that HTTPS directory, not the rest of the site.
  Use a dedicated static directory, a DNS hostname accepted by Add Source,
  and one private IPv4 or IPv6 address (not a subnet, loopback or link-local).
- Host the manifest, optional signature, versions indexes and KOReader ZIP
  assets under the same directory. Use simple paths without escaping,
  redirects or query strings. The backend connects directly to the pinned
  IP and still verifies TLS against the hostname. It does not use a proxy.
- The pin is not a signature or automatic trust decision. Normal source
  warnings still apply. Neither a source URL nor a package can set the pin.
  This option does not change ZenPM's self-updater or grant LAN access to
  install scripts or unrelated sources.
