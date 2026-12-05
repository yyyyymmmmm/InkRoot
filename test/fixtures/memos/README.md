# Memos contract fixtures

Real HTTP responses recorded from official Memos release binaries,
used by `test/unit/memos_contract_test.dart` to pin the client parser
to actual server shapes (instead of hand-written mocks).

## Recorded versions

| Directory | Binary | Source | Recorded |
|---|---|---|---|
| `v0.29.1/` | `memos_0.29.1_linux_amd64.tar.gz` (18,456,467 bytes, sha256 verified against release `checksums.txt`) | github.com/usememos/memos release `v0.29.1` | 2026-12-05 |
| `v26.11.3/` | `memos_26.11.3_linux_amd64.tar.gz` (26,098,183 bytes, sha256 verified) | github.com/usememos/memos release `26.11.3` (no `v` prefix) | 2026-12-05 |

`profile_private.json` / `memos_anon_private.json` in `v26.11.3/` were
recorded from a second 26.11.3 instance started **without**
`--instance-url` (private access mode); all other 26.11.3 fixtures
come from an instance started with `--instance-url`.

## Sanitization

- `accessToken` values are replaced with `REDACTED_ACCESS_TOKEN`.
- The account is a throwaway (`contractuser`, `contract@example.com`)
  created on a local instance; no real credentials appear anywhere.
- IDs, timestamps and commit hashes are as recorded.

## How to re-record

1. Download the linux_amd64 tarball for the target release from
   github.com/usememos/memos/releases and verify `checksums.txt`.
2. Start it on a scratch port with an isolated data dir:
   `./memos --port 15230 --data /tmp/memos-data`
   (26.10+: add `--instance-url http://127.0.0.1:15231` for public
   mode; omit it to record private-mode shapes.)
3. Drive the flow with curl or a script: profile → create first user
   (`POST {prefix}/users`, becomes admin) → signin → auth/me →
   empty memo list → create/update/pin memos → relations →
   attachment upload → list (incl. `pageSize=1000`) → user update →
   delete → signout. Prefix is `/api/v1` up to 0.31, `/api` from
   26.10.
4. Sanitize tokens as above, pretty-print JSON, keep filenames.

## Verified facts pinned by these fixtures (2026-12-05)

- Empty memo list is `{"memos":[],"nextPageToken":""}` on both
  versions — the client's schema guard (reject `{}`) does not
  false-positive on a genuinely empty account.
- `pageSize=1000` is accepted (200) on both versions.
- The user display-name field is `displayName` on both versions;
  `nickname` does not exist (PATCH with `updateMask=nickname` → 400,
  see `user_update_nickname_error.json`).
- Signin token field is `accessToken` on both; expiry field was
  renamed `accessTokenExpiresAt` (0.29.1) → `accessTokenExpireTime`
  (26.11.3).
- Old routes: `GET /api/v1/workspace/profile` → 404 on 0.29.1,
  410 on 26.11.3; any `/api/v1/...` → 410 on 26.11.3.
- Private mode (26.11.3, no instance URL): anonymous
  `GET /api/instance/profile` still returns 200 with
  `accessMode: INSTANCE_ACCESS_MODE_PRIVATE`; anonymous memo list
  returns 401.
- `signout` does not invalidate the access token on either version
  (auth/me with the same token still returns 200 afterwards).
