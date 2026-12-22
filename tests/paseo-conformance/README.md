# Paseo Phase 1 Cross-Language Wire Conformance & Canary Harness

Zero-dependency, self-contained contract verifier for the **Bot Troupe × Paseo Phase 1** backend and server plugin integration.

All fixtures are pure synthetic open-source test data with zero private paths, credentials, or local machine references.

## Files

- [`vectors.json`](./vectors.json) — Golden HMAC-SHA256 canonical tuple vectors (`hmac-sha256-tuple-v1`), collision-resistance pairs, canonical provider mappings, derived IDs (`paseo_s_`, `paseo_t_`, `paseo_e_`, `agent_id_digest`, `provider_session_digest`), adapter HTTP fixtures, valid/invalid `POST /event` v2 fixtures, canary-poisoned raw Paseo objects, and state-transition invariants.
- [`run-conformance.mjs`](./run-conformance.mjs) — Zero-dependency Node ESM runner supporting three modes.

## Usage

### Mode 1 — Standalone Golden & Schema Conformance (always runs)

```sh
node orca-pet-stage/tests/paseo-conformance/run-conformance.mjs
```

Verifies:
- Exact canonical tuple serialization (`byteLength(UTF8(s)) + ":" + s` joined by `0x00`) and HMAC-SHA256 outputs.
- Collision resistance across case sensitivity, colon injection, embedded `\0`, length-prefix spoofing, UTF-8 multibyte characters (CJK & emoji), whitespace preservation, and key separation.
- Canonical provider normalization (`claude` → `claude-code`, `gemini` → `gemini-cli`, `deepseek` → `deepseek-harness`, etc.).
- Pinned ID formats, lengths (40-char `session_id`/`turn_id`/`event_id`, 64-char hex digests), charset (`[a-z0-9_]`), and distinctness across case, punctuation, and server IDs.
- Adapter HTTP route schemas (`/adapters/capabilities`, `/adapters/register`, `/adapters/renew`, `/adapters/release`) and malformed request rejections.
- `POST /event` v2 strict pair validation (`source: "paseo"` ↔ `harness: "paseo"`), forbidden Phase 1 Paseo fields (`bot`, `display_name`, `summary`, `parent_session_id`, `cwd_basename`, `host_bundle`, `host_pid`), forbidden sensitive keys, >128 char ID rejection, `provider_session_digest` hex validation, `adapter_provider` scoping, and `canceled` ≠ `done` invariant.
- Canary zero-leakage across reference encoding and reduction, multi-permission sticky `asking`, stale close suppression, and `background` / `workspaceBackground` / `internal` / `archived` directory filtering.

### Mode 2 — Auto-Activated Plugin Module Parity (post-merge)

Automatically activates when `orca-pet-stage/paseo-plugin/server/encoding.ts` and `reducer.ts` exist on disk (or pass `--plugin-dir <path>`):

```sh
node orca-pet-stage/tests/paseo-conformance/run-conformance.mjs --plugin-dir path/to/paseo-plugin/server
```

Dynamically imports the TypeScript modules and asserts parity against every golden vector in `vectors.json` plus canary zero-leakage guards.

### Mode 3 — Live / Isolated HTTP Conformance (optional)

Exercises a running loopback server instance (strictly `127.0.0.1` / `localhost` / `::1`) without mutating user hooks or real adapters:

```sh
node orca-pet-stage/tests/paseo-conformance/run-conformance.mjs \
  --live-url http://127.0.0.1:19882 \
  --token-file /path/to/isolated-token
```

Tests:
1. `GET /adapters/capabilities` schema & `matching_algorithm`.
2. `POST /adapters/register` idempotency and competing-writer `409 writer_conflict`.
3. `GET /state` and `GET /health` secret non-leakage (`matching_key`, `writer_nonce`, bearer token).
4. `POST /event` v2 valid Paseo event (including conservative `unverified_overlap_deferred_to_standalone` handling), invalid source/harness pairs (`400 invalid_source_harness_pair`), malformed digest (`400`), and missing `connection_id` (`409 missing_connection_id`).
5. `POST /adapters/renew` active-set reconciliation.
6. `POST /adapters/release` revocation, post-release `409 lease_revoked` on both `/adapters/renew` and `/event`, and post-release re-registration with incremented `generation`.

## Cross-Language Parity Checklist

- **Swift (`CryptoKit`)**: Load `vectors.json` in `PaseoAdapterTests.swift` and assert exact match for `canonical_tuple_vectors` and `identity_vectors` (especially `utf8_cjk` and `utf8_emoji` using UTF-8 byte counts, not `Character.count`).
- **TypeScript (`node:crypto`)**: Match `canonical_tuple_vectors`, `canonical_provider_vectors`, and `identity_vectors` using `Buffer.byteLength(s, "utf8")` (not `s.length`).
