<p align="center">
  <img src="https://raw.githubusercontent.com/Nota-MD/Nota/main/src-tauri/icons/nota.svg" width="82" alt="Nota">
</p>

<h1 align="center">Nota Plugins</h1>

<p align="center">Official Lua extensions for Nota.</p>

<p align="center">
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="https://github.com/Nota-MD/Nota/releases">Nota releases</a> ·
  <a href="https://nota-md.github.io/docs/">Documentation</a>
</p>

Official extensions are installed separately from Nota. Each extension receives only the
capabilities declared in its `plugin.toml`.

<table>
  <tr>
    <td width="50%"><img src="docs/images/ai-assistant.png" alt="AI assistant extension in Nota"></td>
    <td width="50%"><img src="docs/images/writing-stats.png" alt="Writing statistics extension in Nota"></td>
  </tr>
  <tr>
    <td align="center">AI assistant</td>
    <td align="center">Writing statistics</td>
  </tr>
</table>

## Extensions

| Extension | id | Version | Purpose |
|---|---|---:|---|
| AI assistant | `nota.ai` | 0.1.10 | Rewrite, continue, summarize and translate with your own API configuration |
| Backlinks | `nota.backlinks` | 0.1.2 | List incoming, outgoing and unresolved links for the current note |
| CJK spacing | `nota.cjk-spacing` | 0.1.2 | Normalize configurable spaces between Chinese or Japanese text and Latin text |
| Git | `nota.git` | 0.1.3 | Status, diffs, history and commits using system Git |
| Knowledge graph | `nota.graph` | 0.1.2 | Explore notes and their wiki or relative Markdown links in an interactive graph ([details](plugins/graph/README.md)) |
| Slidev | `nota.slidev` | 0.1.5 | Preview the current Markdown document as slides |
| Writing statistics | `nota.stats` | 0.7.2 | Track writing speed and long-term activity; export international-style cards with author identity, custom card copy, an optional date and a website QR code |
| Vim keys | `nota-md.vim` | 0.1.2 | Normal/insert/visual modes, motions, operators, registers, macros, search, Ex commands, JSON profiles and vimrc-style mappings |

## Install

1. Download a `.nota-plugin` package from [Releases](https://github.com/Nota-MD/Nota-plugins/releases).
2. Open **Settings → Extensions → Install from file…** in Nota.
3. Restart Nota after installation.

Development builds discover this repository automatically when `Nota` and `Nota-plugins`
are checked out side by side. Set `NOTA_PLUGINS_DIR` to override that location.

## Repository layout

- `plugins/<id>/plugin.toml` — manifest, capabilities, settings and entry file
- `plugins/<id>/main.lua` — extension entry point
- `plugins/<id>/lang/` — translations keyed by English source strings
- `tools/pack-plugin.py` — package a directory as `.nota-plugin`, with optional signing
- `tools/check.sh` — repository checks and headless extension tests
- `compatibility.json` — host API, per-extension minimum API and extension
  version contract

## Development

```sh
bash tools/check.sh
python3 tools/pack-plugin.py plugins/git
```

The packaging tool requires OpenSSL for signing. Never commit a signing private key.

## Capabilities

Nota does not expose a general-purpose filesystem or network API. An extension only receives
the API tables allowed by its manifest. For example:

```toml
capabilities = [
  "document.read",
  "ui.panel",
  "ui.notify",
]
```

Without `network.http`, `nota.http` does not exist. Without `document.write`, the extension
cannot modify the current document.

Extension API versions use `vMAJOR.MINOR`, for example `v2.6`. Minor versions are backward
compatible and may add APIs. Major versions may contain incompatible changes. A host accepts
extensions from the same major version whose requested minor version is not newer than the
host API.

The `api` in each `plugin.toml` is the minimum host API that extension requires,
not a copy of the newest host API. Thus `v2.3`, `v2.5`, and `v2.6` can coexist.
`compatibility.json.plugin_api` and `latest.json.plugins[].api` must copy the
manifest value exactly; the host version is stored separately.

## Updates and release metadata

Packages and release notes are published under
[Releases](https://github.com/Nota-MD/Nota-plugins/releases).

Machine-readable release metadata is published in [`latest.json`](latest.json). Consumers
should ignore unknown fields. Every GitHub Release uploads this file as `latest.json`;
installed extensions read
`https://github.com/Nota-MD/Nota-plugins/releases/latest/download/latest.json` when they
declare that URL in `[update] manifest`. A release may be labelled beta while still being
GitHub's latest release; this is required for the stable latest-manifest URL to advance.

GitHub Release tags and titles are rolling date snapshots such as
`update-20270101-1`. Extension versions remain independent semantic versions. See
[`docs/RELEASES.md`](docs/RELEASES.md): only changed packages are uploaded, and
unchanged entries in `latest.json` may continue to point at older Releases.

## Contributing

AI-assisted contributions are welcome. The submitter must understand the change, verify asset
licenses and personally run the extension in Nota. See the full
[extension tutorial](https://nota-md.github.io/docs/#/developer/extensions/README).

## License

BSD-2-Clause. See [`../Nota/LICENSE`](https://github.com/Nota-MD/Nota/blob/main/LICENSE).
