# update-20261213-2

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

- AI assistant `0.1.10`
- Backlinks `0.1.2`
- CJK Spacing `0.1.2`
- Git version control `0.1.3`
- Knowledge Graph `0.1.2`
- Slidev Slides `0.1.5`
- Writing Stats `0.7.2`
- Vim key profiles `0.1.2`

## Changes

- All official packages were rebuilt and signed for the 0.21.0-unstable host
  release.
- Development metadata checks now resolve the host exclusively from the local
  `Nota` checkout.
- Extension API and capability compatibility are unchanged.
