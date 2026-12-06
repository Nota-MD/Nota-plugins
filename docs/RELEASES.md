# Rolling releases

GitHub Releases in this repository are rolling distribution snapshots. Their
tags use the release date:

```text
release-20270101
```

Plugin versions remain independent semantic versions in `plugin.toml`. A date
tag never replaces or changes an extension's own version.

## Changed packages only

A rolling release uploads only extension packages whose semantic version
differs from the version in the previous `latest.json`. A source-only change
without a version bump is a release error because clients cannot distinguish it
from the previously published package.

Unchanged plugins are not rebuilt, re-signed or re-uploaded. The new
`latest.json` copies their previous entries exactly, including `file`, `size`,
`sha256`, and the old Release `url`.

The top-level `release` field names the current date tag. The plugin entries may
therefore point into several historical Releases.

## Release invariants

- Old Release assets are immutable. Do not replace an already published package.
- `latest.json` is the only moving pointer.
- The rolling Release must be GitHub's latest release, not a prerelease, because
  clients read `releases/latest/download/latest.json`.
- Release notes must list changed plugins and note that other entries were
  inherited from older Releases.
- Every changed plugin package must be signed by the official extension key.
- The release must fail if a changed package's signer differs from the signer
  recorded for its installed lineage.
- A second release on the same date uses `release-YYYYMMDD.2`,
  `release-YYYYMMDD.3`, and so on; the first remains unsuffixed.

## Client behavior

The client resolves each plugin entry independently. A repository-level rolling
release does not imply that every plugin changed. Updating one extension must
not make unchanged extensions appear newer.
