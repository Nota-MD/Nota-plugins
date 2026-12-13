# update-20261213-1

This rolling update targets Nota extension API v2.6.

## Official signatures

Every package in this update is signed by the official extension key:

```text
b2a70b4312f0ea92
```

Nota does not bundle trusted signers. Verify that fingerprint against the
official publishing channel, then explicitly trust it before packages signed
with this key become `Verified`.

## Updated packages

- AI assistant `0.1.9`
- Backlinks `0.1.1`
- CJK Spacing `0.1.1`
- Git version control `0.1.2`
- Knowledge Graph `0.1.1`
- Slidev Slides `0.1.4`
- Writing Stats `0.7.1`
- Vim key profiles `0.1.1`

## Changes since v0.13.0-beta

- Production extension comments and preset prompts were migrated to English.
- Extension API metadata, compatibility data, `latest.json` and host
  documentation are now checked by one synchronization contract.
- Extension identifiers pass the shared semantic identifier audit.
- Patch versions were raised so existing clients can receive the newly signed
  packages through the rolling updater. Unchanged package history is not
  rewritten.

## Compatibility

Nota `0.19.3-beta` provides extension API v2.6. Extensions requesting v2.3-v2.5
remain compatible. AI assistant requires v2.5; Slidev requires v2.6.
