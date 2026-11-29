# Nota Plugins 0.13.0-beta

This release targets Nota extension API v2.6.

## Slidev 0.1.3

- Theme-less documents can start when Slidev 53's optional default theme
  package is absent.
- The temporary preview uses `--theme=none` without modifying the Markdown
  source.
- Explicitly named themes are still validated and are never silently replaced.

## AI assistant 0.1.8

- Managed persona storage and editing.
- Centralized preset handling and hardened streaming behavior.
- Nota v2.5 settings and API support.

## Compatibility

Nota 0.19.3-beta provides extension API v2.6. Older plugins requesting v2.3-v2.5
remain compatible. Plugins requiring v2.6 require Nota 0.19.3-beta or newer.
