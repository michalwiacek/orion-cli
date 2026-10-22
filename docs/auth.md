# Auth and headers

Orion attaches auth and extra headers per profile. Nothing is service-specific: the same
mechanism covers a static bearer token, an API-key header, a session cookie or an OAuth2
`client_credentials` flow (for example AWS Cognito).

## Profile config

```json
{
  "current_profile": "dsp-uat",
  "profiles": {
    "dsp-uat": {
      "base_url": "https://uat.trader.adgear.com",
      "openapi_spec": "./dsp.yaml",
      "headers": { "type": "buyer", "account_id": "env:DSP_ACCOUNT_ID" },
      "auth": {
        "type": "oauth2_client_credentials",
        "token_url": "https://trader-uat.auth.us-east-1.amazoncognito.com/oauth2/token",
        "client_id": "env:DSP_UAT_CLIENT_ID",
        "client_secret": "cmd:vault kv get -field=client_secret secret/orion/dsp-uat",
        "scope": "rtb-trader-service-uat/read"
      }
    },
    "cpa-dev": {
      "base_url": "http://localhost:3333",
      "auth": { "type": "bearer", "token": "env:CPA_TOKEN" }
    }
  }
}
```

`headers` and `auth` may also sit at the top level of a config file (used when no profile applies).

### Auth types

| `type` | Fields | Sends |
| --- | --- | --- |
| `none` | | nothing |
| `bearer` | `token` | `Authorization: Bearer <token>` |
| `header` | `name`, `value` | `<name>: <value>` (API keys) |
| `cookie` | `name`, `value` | `Cookie: <name>=<value>` |
| `oauth2_client_credentials` | `token_url`, `client_id`, `client_secret`, optional `scope`, `audience`, `client_auth` (`body` default, or `basic`), `refresh_skew_seconds` (default 120) | `Authorization: Bearer <access_token>` |

### Secret references

Any string value in `auth` or `headers` can be:

- `env:NAME`: environment variable `NAME`
- `cmd:COMMAND`: trimmed stdout of `/bin/sh -c COMMAND` (vault, pass, 1password CLI, ...)
- anything else: literal value

`orion doctor` warns about literal secrets in the project config (`.orion/config.json`),
since that file is the one most likely to be committed.

## Selecting a profile

Precedence: `--profile NAME` flag, then `ORION_PROFILE`, then `current_profile` (`orion use NAME`).
An explicitly selected profile overrides top-level `base_url` / `openapi_spec` / `headers` / `auth`.

## Header precedence

profile `headers` < auth header < `--header 'Name: value'` on the command line.
Names are compared case-insensitively.

## Origin check

Profile headers and auth are only attached when the request URL has the same origin
(scheme, host, port) as the profile `base_url`. Calling an absolute URL on another host
(or rerunning such a history entry) prints a warning and sends no credentials.
`--header` values are always sent.

## OAuth2 token cache

- Tokens are cached in `$XDG_CACHE_HOME/orion/tokens/` (fallback `~/.cache/orion/tokens/`),
  directory `0700`, files `0600`, one file per `(token_url, client_id, scope, audience)`.
- A cached token is reused until `refresh_skew_seconds` before expiry (default 120 s, which
  matches "regenerate at minute 58" for 60-minute tokens).
- `client_secret` is only resolved (for example a `cmd:` Vault call) when a new token is needed.
- On HTTP 401 `call` and `rerun` fetch a fresh token and retry once.

## Output and secrets

- `--dry-run` / `--explain` never resolve secrets or fetch tokens; they show the source
  (`<from env:X>`, `Bearer <oauth2 client_credentials token>`) and mask sensitive values.
- History (`.orion/call_history.jsonl`) stores no headers.
- `orion curl` renders secrets as shell expressions so they never appear in the printed command:
  `env:X` becomes `${X}`, `cmd:C` becomes `$(C)`, OAuth2 becomes `$(orion auth value --profile NAME)`.
  `--show-secrets` inlines resolved values instead.

## `orion auth`

```bash
orion auth status [--profile NAME]   # type, secret sources, cached token lifetime
orion auth token  [--profile NAME]   # raw token to stdout (bearer / oauth2)
orion auth value  [--profile NAME]   # header value to stdout, e.g. "Bearer ..."
orion auth header [--profile NAME]   # full header line to stdout
orion auth login  [--profile NAME]   # force-fetch a new oauth2 token
orion auth logout [--profile NAME]   # drop the cached oauth2 token
```

```bash
curl -H "$(orion auth header --profile dsp-uat)" -H 'type: admin' https://uat.trader.adgear.com/api/graphql
```

## Example: DSP service-to-service (Cognito)

DSP expects a Cognito JWT plus role headers (`type`, and for buyers `account` or `account_id`).
Request a client via the DSP onboarding process, then:

```json
"dsp-uat": {
  "base_url": "https://uat.trader.adgear.com",
  "headers": { "type": "buyer", "account_id": "187" },
  "auth": {
    "type": "oauth2_client_credentials",
    "token_url": "https://trader-uat.auth.us-east-1.amazoncognito.com/oauth2/token",
    "client_id": "env:DSP_UAT_CLIENT_ID",
    "client_secret": "env:DSP_UAT_CLIENT_SECRET",
    "scope": "rtb-trader-service-uat/read"
  }
}
```

```bash
orion call post:/api/graphql --profile dsp-uat --body @query.json
orion call post:/api/graphql --profile dsp-uat --header 'type: admin' --body @query.json
```
