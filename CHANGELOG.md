# Changelog

All notable changes to this project will be documented in this file.

The format is based on Keep a Changelog and this project follows Semantic Versioning (pre-1.0).

## [Unreleased]

### Changed

- Requires Zig 0.17.x (ported to the `std.Io` interface; runtime handles live in `src/rt.zig`).
- `zig build test` runs all test suites; `zig build run -- <args>` forwards CLI args again.

### Added

- Per-profile auth and headers (`docs/auth.md`):
  - auth types `bearer`, `header`, `cookie`, `oauth2_client_credentials` (cached tokens, refresh before expiry, one retry on 401)
  - secret references `env:VAR` / `cmd:COMMAND` for any auth or header value
  - `--profile NAME` / `ORION_PROFILE` and `--header 'Name: value'` for `call`, `curl` (and `--profile` for `rerun`)
  - `orion auth status|token|value|header|login|logout`
  - credentials are only sent to the profile `base_url` origin; `--dry-run`/`--explain` mask them, `curl` renders them as shell expressions
  - `orion doctor` reports auth type and warns about literal secrets in project config
- Operation-first CLI flow: `list`, `describe`, `call`, `curl`, `config`.
- Layered config support: global + project (`project` overrides `global`).
- OpenAPI loader with JSON and YAML support.
- `$ref` resolution for:
  - local refs (`#/...`)
  - external file refs (`./file.yaml#/...`)
  - HTTP refs (`https://...#/...`)
  - escaped JSON Pointer tokens (`~0`, `~1`)
- Schema summaries for `allOf`, `anyOf`, `oneOf`, `items`, `additionalProperties`.
- `api curl` with:
  - pass-through curl flags (for example `-k`)
  - `--curl-flag FLAG`
  - `--pretty`
  - `--` passthrough
- Open-source project docs and governance files:
  - `LICENSE`, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `SECURITY.md`
  - GitHub Actions CI workflow

