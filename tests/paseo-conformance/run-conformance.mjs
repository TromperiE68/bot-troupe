#!/usr/bin/env node
/**
 * Zero-dependency cross-language conformance & canary security verifier
 * for the Bot Troupe x Paseo Phase 1 wire contract.
 *
 * Modes:
 *   1. Standalone (always runs): verifies golden HMAC-SHA256 tuple vectors,
 *      collision resistance, canonical provider mapping, derived IDs,
 *      POST /event v2 & adapter HTTP schemas, canary zero-leakage, and
 *      reference reducer state-transition invariants.
 *   2. Plugin module parity (auto-activates when ../../paseo-plugin/server/
 *      encoding.ts and reducer.ts exist, or via --plugin-dir <path>):
 *      dynamically imports the Paseo plugin modules and asserts parity
 *      against vectors.json and canary fixtures.
 *   3. Live / isolated HTTP (--live-url http://127.0.0.1:<port> --token-file <path>):
 *      exercises the authenticated adapter lifecycle routes, secret
 *      non-leakage in /state & /health, POST /event v2 pair & field guards,
 *      renewal reconciliation, and lease revocation.
 */

import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const VECTORS_PATH = path.join(__dirname, "vectors.json");

const V2_ALLOWED_KEYS = new Set([
  "v",
  "type",
  "source",
  "harness",
  "event_id",
  "occurred_at_ms",
  "state",
  "session_id",
  "turn_id",
  "seq",
  "activity",
  "cwd_basename",
  "host_bundle",
  "host_pid",
  "host_started_at",
  "connection_id",
  "call_id",
  "parent_session_id",
  "bot",
  "display_name",
  "outcome",
  "tool_count",
  "big_task",
  "summary",
  "bubble_source",
  "simulated",
  "is_simulated",
  "replay",
  "is_replay",
  "demo",
  "is_demo",
  "provider_session_digest",
  "adapter_provider",
]);

const PASEO_FORBIDDEN_FIELDS = new Set([
  "bot",
  "display_name",
  "parent_session_id",
  "summary",
  "cwd_basename",
  "host_bundle",
  "host_pid",
]);

const SENSITIVE_KEYS_LOWER = new Set([
  "prompt",
  "message",
  "last_assistant_message",
  "last-assistant-message",
  "lastassistantmessage",
  "transcript",
  "tool_input",
  "tool_output",
  "toolinput",
  "tooloutput",
  "args",
  "arguments",
  "stdout",
  "stderr",
  "cwd",
  "full_path",
  "fullpath",
  "env",
  "command",
  "token",
  "authorization",
  "api_key",
  "apikey",
  "access_token",
  "accesstoken",
  "refresh_token",
  "refreshtoken",
  "secret",
  "password",
  "passwd",
  "private_key",
  "privatekey",
  "cookie",
  "cookies",
  "session_token",
  "sessiontoken",
  "bearer",
]);

const VALID_SOURCES = new Set(["hook", "orca", "paseo"]);
const VALID_HARNESSES = new Set([
  "claude-code",
  "codex",
  "deepseek-harness",
  "antigravity",
  "cursor",
  "gemini-cli",
  "opencode",
  "orca",
  "external",
  "paseo",
]);
const VALID_STATES = new Set(["idle", "working", "asking", "waiting", "blocked", "done", "failed"]);
const VALID_OUTCOMES = new Set(["success", "failure", "cancellation"]);
const HEX64_RE = /^[0-9a-f]{64}$/;
const PASEO_ID_RE = /^[a-z0-9_]+$/;
const ADAPTER_PROVIDER_RE = /^[a-z0-9_-]{1,48}$/;

// --- Canonical Reference Implementation (Contract Section 3) ---

function canonicalTuple(parts) {
  const sep = Buffer.from([0x00]);
  const segments = parts.map((s) => {
    const body = Buffer.from(s, "utf8");
    const prefix = Buffer.from(`${body.length}:`, "utf8");
    return Buffer.concat([prefix, body]);
  });
  return Buffer.concat(segments.flatMap((seg, i) => (i === 0 ? [seg] : [sep, seg])));
}

function hmacHex(key, parts) {
  return crypto
    .createHmac("sha256", Buffer.from(key, "utf8"))
    .update(canonicalTuple(parts))
    .digest("hex");
}

function canonicalProvider(raw) {
  const trimmed = String(raw).trim().toLowerCase();
  switch (trimmed) {
    case "claude":
    case "claude-code":
      return "claude-code";
    case "codex":
      return "codex";
    case "opencode":
      return "opencode";
    case "cursor":
      return "cursor";
    case "gemini":
    case "gemini-cli":
      return "gemini-cli";
    case "deepseek":
    case "deepseek-harness":
      return "deepseek-harness";
    case "antigravity":
      return "antigravity";
    default:
      return trimmed;
  }
}

function deriveSessionId(profileKey, instanceId, serverId, agentId) {
  return "paseo_s_" + hmacHex(profileKey, ["session", instanceId, serverId, agentId]).slice(0, 32);
}

function deriveTurnId(profileKey, sessionId, nativeTurnIdOrGeneration) {
  return "paseo_t_" + hmacHex(profileKey, ["turn", sessionId, nativeTurnIdOrGeneration]).slice(0, 32);
}

function deriveEventId(profileKey, sessionId, turnId, transition, ordinal) {
  return "paseo_e_" + hmacHex(profileKey, ["event", sessionId, turnId, transition, String(ordinal)]).slice(0, 32);
}

function deriveAgentIdDigest(matchingKey, instanceId, serverId, agentId) {
  return hmacHex(matchingKey, ["paseo-agent", instanceId, serverId, agentId]);
}

function deriveProviderSessionDigest(matchingKey, provider, rawProviderSessionId) {
  return hmacHex(matchingKey, ["provider-session", canonicalProvider(provider), rawProviderSessionId]);
}

// --- Strict Schema Validators ---

function findSensitiveKey(value) {
  if (value === null || typeof value !== "object") return null;
  if (Array.isArray(value)) {
    for (const item of value) {
      const hit = findSensitiveKey(item);
      if (hit) return hit;
    }
    return null;
  }
  for (const [k, v] of Object.entries(value)) {
    if (SENSITIVE_KEYS_LOWER.has(k.toLowerCase())) return k;
    const hit = findSensitiveKey(v);
    if (hit) return hit;
  }
  return null;
}

function validateEventV2(payload) {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return { ok: false, error: "invalid_json" };
  }
  const sensitive = findSensitiveKey(payload);
  if (sensitive) {
    return { ok: false, error: "forbidden_sensitive_field", detail: sensitive };
  }
  if (payload.source === "paseo") {
    for (const key of Object.keys(payload)) {
      if (PASEO_FORBIDDEN_FIELDS.has(key)) {
        return { ok: false, error: "forbidden_paseo_field", detail: key };
      }
    }
  }
  for (const key of Object.keys(payload)) {
    if (!V2_ALLOWED_KEYS.has(key)) {
      return { ok: false, error: "unexpected_field", detail: key };
    }
  }
  if (payload.v !== 2) return { ok: false, error: "unsupported_version" };
  if (payload.type !== "agent.status") return { ok: false, error: "unsupported_event_type" };
  if (!VALID_SOURCES.has(payload.source)) return { ok: false, error: "invalid_field_value", detail: "source" };
  if (!VALID_HARNESSES.has(payload.harness)) return { ok: false, error: "invalid_field_value", detail: "harness" };

  // Strict v2 Paseo pair check
  if ((payload.source === "paseo") !== (payload.harness === "paseo")) {
    return { ok: false, error: "invalid_source_harness_pair" };
  }

  // Required event_id & occurred_at_ms
  if (typeof payload.event_id !== "string" || payload.event_id.length === 0 || payload.event_id.length > 128) {
    return { ok: false, error: "invalid_field_value", detail: "event_id" };
  }
  if (!Number.isInteger(payload.occurred_at_ms) || payload.occurred_at_ms <= 0) {
    return { ok: false, error: "invalid_field_value", detail: "occurred_at_ms" };
  }

  // State
  if (!VALID_STATES.has(payload.state)) {
    return { ok: false, error: "invalid_field_value", detail: "state" };
  }

  // Optional identifiers length <= 128
  for (const field of ["session_id", "turn_id", "connection_id"]) {
    if (payload[field] !== undefined) {
      if (typeof payload[field] !== "string" || payload[field].length === 0 || payload[field].length > 128) {
        return { ok: false, error: "invalid_field_value", detail: field };
      }
    }
  }

  if (payload.source === "paseo") {
    if (typeof payload.connection_id !== "string" || payload.connection_id.length === 0) {
      return { ok: false, error: "missing_connection_id" };
    }
    if (payload.session_id !== undefined && !PASEO_ID_RE.test(payload.session_id)) {
      return { ok: false, error: "invalid_field_value", detail: "session_id" };
    }
    if (payload.turn_id !== undefined && !PASEO_ID_RE.test(payload.turn_id)) {
      return { ok: false, error: "invalid_field_value", detail: "turn_id" };
    }
    if (!PASEO_ID_RE.test(payload.event_id)) {
      return { ok: false, error: "invalid_field_value", detail: "event_id" };
    }
  }

  if (payload.provider_session_digest !== undefined) {
    if (typeof payload.provider_session_digest !== "string" || !HEX64_RE.test(payload.provider_session_digest)) {
      return { ok: false, error: "invalid_field_value", detail: "provider_session_digest" };
    }
  }

  if (payload.adapter_provider !== undefined) {
    if (payload.source !== "paseo") {
      return { ok: false, error: "invalid_field_value", detail: "adapter_provider" };
    }
    if (typeof payload.adapter_provider !== "string" || !ADAPTER_PROVIDER_RE.test(payload.adapter_provider)) {
      return { ok: false, error: "invalid_field_value", detail: "adapter_provider" };
    }
  }

  if (payload.outcome !== undefined) {
    if (!VALID_OUTCOMES.has(payload.outcome)) {
      return { ok: false, error: "invalid_field_value", detail: "outcome" };
    }
    if (payload.state === "done" && payload.outcome !== "success") {
      return { ok: false, error: "invalid_outcome_state_pair" };
    }
    if (payload.state === "failed" && payload.outcome !== "failure") {
      return { ok: false, error: "invalid_outcome_state_pair" };
    }
    if (payload.outcome === "cancellation" && payload.state !== "idle") {
      return { ok: false, error: "invalid_outcome_state_pair" };
    }
  }

  return { ok: true };
}

function validateAdapterRequest(endpoint, payload) {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) return false;
  if (payload.v !== 1 || payload.source !== "paseo") return false;
  if (typeof payload.instance_id !== "string" || payload.instance_id.length < 1 || payload.instance_id.length > 128) return false;
  if (typeof payload.writer_nonce !== "string" || payload.writer_nonce.length < 16 || payload.writer_nonce.length > 128) return false;
  if (endpoint === "POST /adapters/register") {
    return Array.isArray(payload.capabilities);
  }
  if (typeof payload.connection_id !== "string" || payload.connection_id.length < 1 || payload.connection_id.length > 128) return false;
  if (endpoint === "POST /adapters/renew") {
    if (!Array.isArray(payload.active_session_ids)) return false;
    if (!Array.isArray(payload.claims)) return false;
    for (const c of payload.claims) {
      if (!HEX64_RE.test(c.agent_id_digest) || !HEX64_RE.test(c.provider_session_digest)) return false;
      if (typeof c.session_id !== "string" || c.session_id.length < 1 || c.session_id.length > 128) return false;
      if (typeof c.provider !== "string" || !ADAPTER_PROVIDER_RE.test(c.provider)) return false;
      if (typeof c.certified !== "boolean") return false;
    }
  }
  return true;
}

// --- Reference Reducer for Canary & Transition Checks ---

function isEligibleDirectoryAgent(agent) {
  return Boolean(agent && !agent.background && !agent.workspaceBackground && !agent.internal && !agent.archivedAt);
}

function reduceSequence(seq, profileKey, connectionId) {
  const sessionId = deriveSessionId(profileKey, "paseo-profile-01", seq.server_id, seq.agent_id);
  const pendingPermissions = new Set();
  let currentTurnId = null;
  let active = false;
  let ordinal = 0;
  const emitted = [];

  for (const step of seq.steps) {
    let emission = null;
    if (step.kind === "agent.turn.before") {
      currentTurnId = step.turnId;
      active = true;
      ordinal += 1;
      emission = { state: "working" };
    } else if (step.kind === "permission.added") {
      pendingPermissions.add(step.permissionId);
      ordinal += 1;
      emission = { state: "asking" };
    } else if (step.kind === "permission.resolved") {
      pendingPermissions.delete(step.permissionId);
      active = Boolean(step.active);
      ordinal += 1;
      if (pendingPermissions.size > 0) {
        emission = { state: "asking" };
      } else if (active) {
        emission = { state: "working" };
      } else {
        emission = { state: "idle" };
      }
    } else if (step.kind === "agent.turn.after") {
      pendingPermissions.clear();
      active = false;
      ordinal += 1;
      const kind = step.outcome?.kind;
      if (kind === "completed") emission = { state: "done", outcome: "success" };
      else if (kind === "failed") emission = { state: "failed", outcome: "failure" };
      else if (kind === "canceled") emission = { state: "idle", outcome: "cancellation" };
    } else if (step.kind === "agent.closed") {
      if (step.turnId && currentTurnId && step.turnId !== currentTurnId) {
        emission = null; // stale close suppressed
      } else {
        active = false;
        ordinal += 1;
        emission = { state: "idle" };
      }
    }

    if (step.expect?.emit === false) {
      assert.equal(emission, null, `step ${seq.name}/${step.kind} should suppress emission`);
      continue;
    }

    assert.ok(emission, `step ${seq.name}/${step.kind} should emit`);
    assert.equal(emission.state, step.expect.state, `step ${seq.name}/${step.kind} state mismatch`);
    assert.equal(emission.outcome, step.expect.outcome, `step ${seq.name}/${step.kind} outcome mismatch`);

    const turnId = deriveTurnId(profileKey, sessionId, currentTurnId ?? "gen_0");
    const eventId = deriveEventId(profileKey, sessionId, turnId, emission.state, ordinal);
    const event = {
      v: 2,
      type: "agent.status",
      source: "paseo",
      harness: "paseo",
      connection_id: connectionId,
      session_id: sessionId,
      turn_id: turnId,
      seq: ordinal,
      event_id: eventId,
      occurred_at_ms: step.ts,
      state: emission.state,
      ...(emission.outcome ? { outcome: emission.outcome } : {}),
      adapter_provider: canonicalProvider(seq.provider),
    };
    const res = validateEventV2(event);
    assert.equal(res.ok, true, `emitted event failed schema check: ${JSON.stringify(res)}`);
    emitted.push(event);
  }
  return emitted;
}

function assertNoCanaries(label, value, canaryTokens) {
  const serialized = typeof value === "string" ? value : JSON.stringify(value);
  const lower = serialized.toLowerCase();
  for (const token of canaryTokens) {
    assert.equal(serialized.includes(token), false, `${label} leaked canary token: ${token}`);
    assert.equal(lower.includes(token.toLowerCase()), false, `${label} leaked lowercased canary token: ${token}`);
  }
}

// --- Test Runner Helper ---

function createSuite(name) {
  let passed = 0;
  let failed = 0;
  const failures = [];
  async function check(label, fn) {
    try {
      await fn();
      passed += 1;
      console.log(`  PASS  ${label}`);
    } catch (err) {
      failed += 1;
      failures.push({ label, err });
      console.error(`  FAIL  ${label}: ${err.message}`);
    }
  }
  return { name, check, stats: () => ({ passed, failed, failures }) };
}

// --- Mode 1: Standalone Golden Conformance ---

async function runMode1(vectors) {
  console.log("\n=== Mode 1: Standalone Golden Vectors & Wire Conformance ===");
  const suite = createSuite("Mode 1");
  const { keys } = vectors;

  await suite.check("canonical_tuple_vectors exact byte-length, hex, and HMAC-SHA256", () => {
    assert.ok(vectors.canonical_tuple_vectors.length >= 15);
    for (const v of vectors.canonical_tuple_vectors) {
      const tupleBytes = canonicalTuple(v.parts);
      assert.equal(tupleBytes.length, v.canonical_utf8_byte_length, `${v.name} byte length`);
      assert.equal(tupleBytes.toString("hex"), v.canonical_hex, `${v.name} canonical hex`);
      const digest = hmacHex(keys[v.key_name], v.parts);
      assert.equal(digest, v.hmac_sha256_hex, `${v.name} hmac`);
      assert.match(digest, HEX64_RE, `${v.name} lowercase hex64`);
    }
  });

  await suite.check("collision_resistance_pairs produce distinct digests (and distinct bytes for same key)", () => {
    const byName = new Map(vectors.canonical_tuple_vectors.map((v) => [v.name, v]));
    for (const [aName, bName] of vectors.collision_resistance_pairs) {
      const a = byName.get(aName);
      const b = byName.get(bName);
      assert.ok(a && b, `missing pair member ${aName} / ${bName}`);
      if (a.key_name === b.key_name) {
        assert.notEqual(a.canonical_hex, b.canonical_hex, `${aName} vs ${bName} canonical bytes`);
      } else {
        assert.equal(a.canonical_hex, b.canonical_hex, `${aName} vs ${bName} key-separation pair should share bytes`);
      }
      assert.notEqual(a.hmac_sha256_hex, b.hmac_sha256_hex, `${aName} vs ${bName} hmac`);
    }
  });

  await suite.check("canonical_provider_vectors normalize cleanly", () => {
    for (const v of vectors.canonical_provider_vectors) {
      assert.equal(canonicalProvider(v.input), v.expected, `provider ${JSON.stringify(v.input)}`);
    }
  });

  await suite.check("identity_vectors match format, length, charset, and distinctness", () => {
    const byName = new Map();
    for (const v of vectors.identity_vectors) {
      const s = deriveSessionId(keys.profile_key, v.instance_id, v.server_id, v.agent_id);
      const t = deriveTurnId(keys.profile_key, s, v.native_turn_id);
      const e = deriveEventId(keys.profile_key, s, t, v.transition, v.ordinal);
      const a = deriveAgentIdDigest(keys.matching_key, v.instance_id, v.server_id, v.agent_id);
      const p = deriveProviderSessionDigest(keys.matching_key, v.provider_input, v.raw_provider_session_id);

      assert.equal(s, v.expected.session_id, `${v.name} session_id`);
      assert.equal(t, v.expected.turn_id, `${v.name} turn_id`);
      assert.equal(e, v.expected.event_id, `${v.name} event_id`);
      assert.equal(a, v.expected.agent_id_digest, `${v.name} agent_id_digest`);
      assert.equal(p, v.expected.provider_session_digest, `${v.name} provider_session_digest`);

      assert.equal(s.length, 40);
      assert.equal(t.length, 40);
      assert.equal(e.length, 40);
      assert.equal(a.length, 64);
      assert.equal(p.length, 64);
      assert.match(s, /^paseo_s_[0-9a-f]{32}$/);
      assert.match(t, /^paseo_t_[0-9a-f]{32}$/);
      assert.match(e, /^paseo_e_[0-9a-f]{32}$/);
      assert.match(a, HEX64_RE);
      assert.match(p, HEX64_RE);
      assert.match(s, PASEO_ID_RE);
      byName.set(v.name, v.expected);
    }

    // Distinctness across case, punctuation, and server
    assert.notEqual(byName.get("case_variant_upper").session_id, byName.get("case_variant_lower").session_id);
    assert.notEqual(byName.get("case_variant_upper").agent_id_digest, byName.get("case_variant_lower").agent_id_digest);
    // Provider alias parity ("gemini" === "gemini-cli")
    assert.equal(byName.get("case_variant_upper").provider_session_digest, byName.get("case_variant_lower").provider_session_digest);
    assert.notEqual(byName.get("punct_variant_colon").session_id, byName.get("punct_variant_underscore").session_id);
    assert.notEqual(byName.get("primary_agent").session_id, byName.get("cross_server_beta").session_id);
  });

  await suite.check("http_fixtures adapter contract shapes & invalid rejections", () => {
    const { http_fixtures: h } = vectors;
    assert.equal(h.capabilities_response.ok, true);
    assert.equal(h.capabilities_response.v, 1);
    assert.equal(h.capabilities_response.matching_algorithm, "hmac-sha256-tuple-v1");
    assert.match(h.capabilities_response.matching_key, HEX64_RE);
    assert.ok(h.capabilities_response.supported_adapters.includes("paseo"));
    assert.equal(h.capabilities_response.overlap_policy, "conservative_standalone_on_unverified");

    assert.equal(validateAdapterRequest("POST /adapters/register", h.register_request), true);
    assert.equal(validateAdapterRequest("POST /adapters/renew", h.renew_request), true);
    assert.equal(validateAdapterRequest("POST /adapters/release", h.release_request), true);
    assert.equal(h.register_conflict_response.error, "writer_conflict");
    assert.equal(h.release_response.revoked, true);

    for (const inv of h.invalid_adapter_requests) {
      assert.equal(validateAdapterRequest(inv.endpoint, inv.payload), false, `${inv.name} must be rejected`);
    }
  });

  await suite.check("event_v2_fixtures valid payloads pass strict validator", () => {
    for (const item of vectors.event_v2_fixtures.valid) {
      const res = validateEventV2(item.payload);
      assert.equal(res.ok, true, `${item.name}: ${JSON.stringify(res)}`);
    }
  });

  await suite.check("event_v2_fixtures invalid payloads rejected with expected error", () => {
    for (const item of vectors.event_v2_fixtures.invalid) {
      const res = validateEventV2(item.payload);
      assert.equal(res.ok, false, `${item.name} must fail`);
      assert.equal(res.error, item.expected_error, `${item.name} error mismatch`);
    }
  });

  await suite.check("canary_fixtures poison inputs contain canaries & reference encoding/reducer leaks zero", () => {
    const { canary_tokens, poisoned_agents, poisoned_hook_sequences } = vectors.canary_fixtures;
    const rawBlob = JSON.stringify({ poisoned_agents, poisoned_hook_sequences });
    for (const token of canary_tokens) {
      assert.equal(rawBlob.includes(token), true, `canary ${token} must appear in raw poisoned fixtures`);
    }

    const eligible = poisoned_agents.filter(isEligibleDirectoryAgent);
    assert.equal(eligible.length, 1, "only non-background, non-internal, non-archived agent should pass filter");
    assert.equal(eligible[0].id, "agt_canary_visible_01");

    const connId = vectors.http_fixtures.register_response.connection_id;
    const emittedRecords = [];
    for (const agent of eligible) {
      const sessionId = deriveSessionId(keys.profile_key, "paseo-profile-01", agent.serverId, agent.id);
      const agentIdDigest = deriveAgentIdDigest(keys.matching_key, "paseo-profile-01", agent.serverId, agent.id);
      const providerDigest = deriveProviderSessionDigest(keys.matching_key, agent.provider, agent.runtimeInfo.sessionId);
      emittedRecords.push({
        session_id: sessionId,
        agent_id_digest: agentIdDigest,
        provider: canonicalProvider(agent.provider),
        provider_session_digest: providerDigest,
        certified: false,
      });
    }
    for (const seq of poisoned_hook_sequences) {
      emittedRecords.push(...reduceSequence(seq, keys.profile_key, connId));
    }

    assertNoCanaries("reference_encoded_and_reduced_outputs", emittedRecords, canary_tokens);
  });

  await suite.check("vectors.json contains zero private local paths", () => {
    const raw = fs.readFileSync(VECTORS_PATH, "utf8");
    assert.equal(raw.includes("/Users/"), false, "no /Users/ path in fixtures");
    assert.equal(/C:\\\\Users\\\\/i.test(raw), false, "no Windows user path in fixtures");
  });

  return suite.stats();
}

// --- Mode 2: Auto-Activated Plugin Module Conformance ---

function pickFn(mod, names) {
  for (const name of names) {
    if (typeof mod?.[name] === "function") return mod[name];
    if (typeof mod?.default?.[name] === "function") return mod.default[name];
  }
  return null;
}

async function runMode2(vectors, pluginDir) {
  const encodingPath = path.join(pluginDir, "encoding.ts");
  const reducerPath = path.join(pluginDir, "reducer.ts");
  const hasEncoding = fs.existsSync(encodingPath);
  const hasReducer = fs.existsSync(reducerPath);

  console.log("\n=== Mode 2: Paseo Plugin Module Parity ===");
  if (!hasEncoding && !hasReducer) {
    console.log(`  SKIP  ${pluginDir} not present yet (pre-merge standalone run).`);
    return { passed: 0, failed: 0, skipped: true };
  }

  const suite = createSuite("Mode 2");
  const { keys } = vectors;

  if (hasEncoding) {
    let encMod;
    try {
      encMod = await import(pathToFileURL(encodingPath).href);
    } catch (err) {
      await suite.check("import encoding.ts", () => {
        throw err;
      });
      return suite.stats();
    }

    const fnTuple = pickFn(encMod, ["canonicalTuple", "encodeCanonicalTuple"]);
    const fnHmac = pickFn(encMod, ["hmacHex", "hmacSha256Hex", "computeHmacHex"]);
    const fnProvider = pickFn(encMod, ["canonicalProvider", "canonicalizeProvider", "normalizeProvider"]);
    const fnSession = pickFn(encMod, ["sessionId", "encodeSessionId", "deriveSessionId"]);
    const fnTurn = pickFn(encMod, ["turnId", "encodeTurnId", "deriveTurnId"]);
    const fnEvent = pickFn(encMod, ["eventId", "encodeEventId", "deriveEventId"]);
    const fnAgentDigest = pickFn(encMod, ["agentIdDigest", "encodeAgentIdDigest", "deriveAgentIdDigest"]);
    const fnProviderDigest = pickFn(encMod, ["providerSessionDigest", "encodeProviderSessionDigest", "deriveProviderSessionDigest"]);

    await suite.check("encoding.ts exports expected canonical functions", () => {
      assert.ok(fnTuple || fnHmac, `encoding.ts missing tuple/hmac exports (found: ${Object.keys(encMod).join(", ")})`);
    });

    if (fnTuple) {
      await suite.check("encoding.ts canonicalTuple matches all golden vectors", () => {
        for (const v of vectors.canonical_tuple_vectors) {
          const out = Buffer.from(fnTuple(v.parts));
          assert.equal(out.toString("hex"), v.canonical_hex, `${v.name} canonical hex`);
        }
      });
    }

    if (fnHmac) {
      await suite.check("encoding.ts hmacHex matches all golden vectors", () => {
        for (const v of vectors.canonical_tuple_vectors) {
          const out = fnHmac(keys[v.key_name], v.parts);
          assert.equal(out, v.hmac_sha256_hex, `${v.name} hmac`);
        }
      });
    }

    if (fnProvider) {
      await suite.check("encoding.ts canonicalProvider matches all vectors", () => {
        for (const v of vectors.canonical_provider_vectors) {
          assert.equal(fnProvider(v.input), v.expected, `provider ${v.input}`);
        }
      });
    }

    if (fnSession || fnTurn || fnEvent || fnAgentDigest || fnProviderDigest) {
      await suite.check("encoding.ts identity helpers match golden identity vectors", () => {
        for (const v of vectors.identity_vectors) {
          if (fnSession) {
            assert.equal(fnSession(keys.profile_key, v.instance_id, v.server_id, v.agent_id), v.expected.session_id, `${v.name} session_id`);
          }
          if (fnTurn) {
            assert.equal(fnTurn(keys.profile_key, v.expected.session_id, v.native_turn_id), v.expected.turn_id, `${v.name} turn_id`);
          }
          if (fnEvent) {
            assert.equal(fnEvent(keys.profile_key, v.expected.session_id, v.expected.turn_id, v.transition, v.ordinal), v.expected.event_id, `${v.name} event_id`);
          }
          if (fnAgentDigest) {
            assert.equal(fnAgentDigest(keys.matching_key, v.instance_id, v.server_id, v.agent_id), v.expected.agent_id_digest, `${v.name} agent_id_digest`);
          }
          if (fnProviderDigest) {
            assert.equal(fnProviderDigest(keys.matching_key, v.provider_input, v.raw_provider_session_id), v.expected.provider_session_digest, `${v.name} provider_session_digest`);
          }
        }
      });
    }
  } else {
    console.log(`  WARN  Missing ${encodingPath}`);
  }

  if (hasReducer) {
    const directoryPath = path.join(pluginDir, "directory.ts");
    await suite.check("reducer.ts imports cleanly and real PaseoReducer + sanitizeAgentRecord emit valid canary-free events", async () => {
      assert.equal(fs.existsSync(directoryPath), true, `Missing required module ${directoryPath}`);
      const redMod = await import(pathToFileURL(reducerPath).href);
      const dirMod = await import(pathToFileURL(directoryPath).href);
      assert.equal(typeof redMod.PaseoReducer, "function", "reducer.ts must export PaseoReducer class");
      assert.equal(typeof dirMod.sanitizeAgentRecord, "function", "directory.ts must export sanitizeAgentRecord");

      const src = fs.readFileSync(reducerPath, "utf8");
      // Static guard: Paseo Phase 1 reducer must never emit forbidden wire keys
      for (const forbidden of ["display_name:", "cwd_basename:", "parent_session_id:", "host_bundle:", "host_pid:", "summary:"]) {
        assert.equal(src.includes(forbidden), false, `reducer.ts appears to construct forbidden wire key ${forbidden}`);
      }

      const { canary_tokens, poisoned_agents, poisoned_hook_sequences } = vectors.canary_fixtures;
      const connId = vectors.http_fixtures.register_response.connection_id;
      let clock = 1_797_927_700_000;
      const emitted = [];

      const reducer = new redMod.PaseoReducer({
        identity: { instanceId: "paseo-profile-01", profileKey: keys.profile_key },
        getConnectionId: () => connId,
        isWorkspaceVisible: (_serverId, workspaceId) => workspaceId !== "ws-bg",
        isSnapshotLoaded: () => true,
        isStreamLive: () => true,
        onEmit: (event) => emitted.push(event),
        now: () => clock,
      });
      reducer.setStreamLive(true);

      // Run poisoned raw agents through real sanitizeAgentRecord (mapping workspaceBackground -> ws-bg).
      const sanitizedAgents = [];
      for (const raw of poisoned_agents) {
        const entry = dirMod.sanitizeAgentRecord({
          ...raw,
          workspaceId: raw.workspaceBackground ? "ws-bg" : "ws-vis",
        });
        assert.ok(entry, `sanitizeAgentRecord returned null for ${raw.id}`);
        sanitizedAgents.push(entry);
      }

      // 1. Directory snapshot: only agt_canary_visible_01 is eligible and emits working.
      reducer.onDirectorySnapshot(sanitizedAgents);
      assert.equal(emitted.length, 1, `expected exactly 1 event from poisoned snapshot, got ${emitted.length}`);
      assert.equal(emitted[0].state, "working", "visible running agent must emit working");

      // Claims must hash raw providerSessionId and leak zero canaries.
      const claims = reducer.getClaims(keys.matching_key);
      assert.equal(claims.length, 1, "expected 1 claim for eligible running agent");
      assert.equal(claims[0].certified, false, "Phase 1 claims must be uncertified");
      assert.match(claims[0].provider_session_digest, HEX64_RE);
      assert.match(claims[0].agent_id_digest, HEX64_RE);
      assertNoCanaries("real_PaseoReducer_claims", claims, canary_tokens);

      // 2. Drive every poisoned hook sequence through the REAL PaseoReducer instance.
      const visibleEntry = sanitizedAgents.find((a) => a.agentId === "agt_canary_visible_01");
      assert.ok(visibleEntry, "missing agt_canary_visible_01 entry");
      const activePerms = new Set();
      let sequenceEmittedCount = 0;

      for (const seq of poisoned_hook_sequences) {
        const beforeSeqCount = emitted.length;
        for (const step of seq.steps) {
          clock = step.ts;
          const beforeStepCount = emitted.length;
          if (step.kind === "agent.turn.before") {
            reducer.onTurnBefore({
              agent: {
                id: seq.agent_id,
                serverId: seq.server_id,
                workspaceId: "ws-vis",
                parentAgentId: null,
                provider: seq.provider,
                background: false,
              },
              turnId: step.turnId,
              prompt: step.prompt,
              text: step.title,
            });
            assert.equal(emitted.length, beforeStepCount + 1, `${seq.name}/agent.turn.before must emit`);
            assert.equal(emitted.at(-1).state, step.expect.state);
          } else if (step.kind === "permission.added") {
            activePerms.add(step.permissionId);
            reducer.onDirectoryUpsert({
              ...visibleEntry,
              status: "running",
              activeTurnId: "turn_seq_1",
              pendingPermissionIds: new Set(activePerms),
            });
            if (activePerms.size === 1) {
              assert.equal(emitted.length, beforeStepCount + 1, `${seq.name}/permission.added first must emit asking`);
              assert.equal(emitted.at(-1).state, "asking");
            } else {
              // Already asking; real reducer avoids duplicate asking emission.
              assert.equal(emitted.length, beforeStepCount, `${seq.name}/permission.added duplicate stays asking`);
            }
          } else if (step.kind === "permission.resolved") {
            activePerms.delete(step.permissionId);
            reducer.onPermissionAfter({
              agent: {
                id: seq.agent_id,
                serverId: seq.server_id,
                workspaceId: "ws-vis",
                parentAgentId: null,
                provider: seq.provider,
                background: false,
              },
              requestId: step.permissionId,
            });
            if (activePerms.size > 0) {
              assert.equal(emitted.length, beforeStepCount, `${seq.name}/permission.resolved with remaining must stay asking`);
              assert.equal(reducer.getPendingPermissionCount(seq.server_id, seq.agent_id), activePerms.size);
            } else {
              assert.equal(emitted.length, beforeStepCount + 1, `${seq.name}/permission.resolved last must emit working`);
              assert.equal(emitted.at(-1).state, step.expect.state);
            }
          } else if (step.kind === "agent.turn.after") {
            activePerms.clear();
            reducer.onTurnAfter({
              agent: {
                id: seq.agent_id,
                serverId: seq.server_id,
                workspaceId: "ws-vis",
                parentAgentId: null,
                provider: seq.provider,
                background: false,
              },
              turnId: step.turnId,
              outcome: step.outcome,
            });
            assert.equal(emitted.length, beforeStepCount + 1, `${seq.name}/agent.turn.after must emit`);
            assert.equal(emitted.at(-1).state, step.expect.state);
            assert.equal(emitted.at(-1).outcome, step.expect.outcome);
          } else if (step.kind === "agent.closed") {
            reducer.onCloseAfter({
              agent: {
                id: seq.agent_id,
                serverId: seq.server_id,
                workspaceId: "ws-vis",
                parentAgentId: null,
                provider: seq.provider,
                background: false,
              },
              turnId: step.turnId,
            });
            if (step.expect?.emit === false) {
              assert.equal(emitted.length, beforeStepCount, `${seq.name}/agent.closed stale must suppress`);
            }
          }
        }
        sequenceEmittedCount += emitted.length - beforeSeqCount;
      }

      // Explicitly fail if the real reducer emitted nothing or skipped sequences.
      assert.ok(sequenceEmittedCount >= 8, `expected >= 8 real reducer sequence events, got ${sequenceEmittedCount}`);
      assert.ok(emitted.length >= 9, `expected >= 9 total real reducer events, got ${emitted.length}`);

      for (const ev of emitted) {
        const res = validateEventV2(ev);
        assert.equal(res.ok, true, `real PaseoReducer event failed v2 schema: ${JSON.stringify(res)}`);
      }
      assertNoCanaries("real_PaseoReducer_outputs", emitted, canary_tokens);
    });

    await suite.check("ordinary PaseoDirectory recovery preserves same activeTurn.turnId monotonic seq and unique event_id through completion", async () => {
      const redMod = await import(pathToFileURL(reducerPath).href);
      const dirMod = await import(pathToFileURL(directoryPath).href);
      const connId = vectors.http_fixtures.register_response.connection_id;
      let clock = 1_797_927_800_000;
      const emitted = [];
      let agentObserver = null;

      let dir;
      const reducer = new redMod.PaseoReducer({
        identity: { instanceId: "paseo-profile-recovery", profileKey: keys.profile_key },
        getConnectionId: () => connId,
        isWorkspaceVisible: () => true,
        isSnapshotLoaded: () => dir.isSnapshotLoaded(),
        isStreamLive: () => dir.isStreamConnected(),
        onEmit: (ev) => emitted.push(ev),
        now: () => clock,
      });

      dir = new dirMod.PaseoDirectory({
        onSnapshot: (agents, meta) => reducer.onDirectorySnapshot(agents, meta),
        onUpsert: (agent) => reducer.onDirectoryUpsert(agent),
        onRemove: (srv, id) => reducer.onDirectoryRemove(srv, id),
        onEpochReset: (kind) => reducer.onEpochReset(kind),
        onStreamStatus: (live) => reducer.setStreamLive(live),
      });

      const initialResult = {
        requestId: "rec_req_1",
        subscriptionId: "sub_rec_1",
        entries: [{
          agent: {
            id: "agt_recovery_1",
            serverId: "srv-alpha",
            workspaceId: "ws-vis",
            provider: "claude",
            status: "running",
            activeTurn: { turnId: "native_turn_rec_1", startedAt: clock },
            pendingPermissions: [],
          },
        }],
        pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
      };

      const sdk = {
        workspaces: {
          async list() {
            return {
              requestId: "rec_ws_1",
              entries: [{ id: "ws-vis", serverId: "srv-alpha", background: false }],
              pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
            };
          },
        },
        agents: {
          async list(params) {
            if (params?.subscribe) {
              return {
                ...initialResult,
                subscription: {
                  get subscriptionId() {
                    return "sub_rec_1";
                  },
                  ready: Promise.resolve(initialResult),
                  subscribe(obs) {
                    agentObserver = obs;
                    obs.snapshot(initialResult);
                    return () => {
                      agentObserver = null;
                    };
                  },
                  async release() {},
                },
              };
            }
            return initialResult;
          },
        },
      };

      await dir.attachIfNeeded(sdk);
      assert.equal(emitted.length, 1);
      assert.equal(emitted[0].state, "working");

      // Accumulate >= 3 events on the same turn: working -> asking -> working -> asking
      clock += 100;
      agentObserver.update({
        type: "agent_update",
        payload: {
          kind: "upsert",
          agent: {
            id: "agt_recovery_1",
            serverId: "srv-alpha",
            workspaceId: "ws-vis",
            provider: "claude",
            status: "running",
            activeTurn: { turnId: "native_turn_rec_1", startedAt: 1_797_927_800_000 },
            pendingPermissions: [{ id: "perm-a" }],
          },
        },
      });
      clock += 100;
      reducer.onPermissionAfter({
        agent: { id: "agt_recovery_1", serverId: "srv-alpha", workspaceId: "ws-vis", parentAgentId: null, provider: "claude", background: false },
        requestId: "perm-a",
      });
      clock += 100;
      agentObserver.update({
        type: "agent_update",
        payload: {
          kind: "upsert",
          agent: {
            id: "agt_recovery_1",
            serverId: "srv-alpha",
            workspaceId: "ws-vis",
            provider: "claude",
            status: "running",
            activeTurn: { turnId: "native_turn_rec_1", startedAt: 1_797_927_800_000 },
            pendingPermissions: [{ id: "perm-b" }],
          },
        },
      });
      assert.equal(emitted.length, 4, "expected 4 events before ordinary directory recovery");

      // Ordinary recovery snapshot: new requestId, NO sync reset reason, permission cleared
      clock += 200;
      agentObserver.snapshot({
        requestId: "rec_req_2",
        subscriptionId: "sub_rec_1",
        entries: [{
          agent: {
            id: "agt_recovery_1",
            serverId: "srv-alpha",
            workspaceId: "ws-vis",
            provider: "claude",
            status: "running",
            activeTurn: { turnId: "native_turn_rec_1", startedAt: 1_797_927_800_000 },
            pendingPermissions: [],
          },
        }],
        pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
      });
      assert.equal(emitted.length, 5, "recovery snapshot clearing perm-b must emit working");

      // Immediately finish the same turn with completed
      clock += 100;
      reducer.onTurnAfter({
        agent: { id: "agt_recovery_1", serverId: "srv-alpha", workspaceId: "ws-vis", parentAgentId: null, provider: "claude", background: false },
        turnId: "native_turn_rec_1",
        outcome: { kind: "completed" },
      });
      assert.equal(emitted.length, 6);

      const expectedTurnId = emitted[0].turn_id;
      const seenEventIds = new Set();
      for (let i = 0; i < emitted.length; i += 1) {
        const ev = emitted[i];
        const res = validateEventV2(ev);
        assert.equal(res.ok, true, `recovery event ${i} failed v2 schema: ${JSON.stringify(res)}`);
        assert.equal(ev.turn_id, expectedTurnId, `recovery event ${i} changed turn_id`);
        assert.equal(seenEventIds.has(ev.event_id), false, `duplicate event_id at ${i}: ${ev.event_id}`);
        seenEventIds.add(ev.event_id);
        if (i > 0) {
          assert.ok(ev.seq > emitted[i - 1].seq, `non-monotonic seq at ${i}: ${ev.seq} <= ${emitted[i - 1].seq}`);
        }
      }
      assert.deepEqual(emitted.map((e) => e.state), ["working", "asking", "working", "asking", "working", "done"]);
      assert.equal(emitted.at(-1).outcome, "success");
      dir.dispose();
    });
  } else {
    console.log(`  WARN  Missing ${reducerPath}`);
  }

  return suite.stats();
}

// --- Mode 3: Optional Live / Isolated HTTP Conformance ---

function assertLoopbackUrl(rawUrl) {
  let parsed;
  try {
    parsed = new URL(rawUrl);
  } catch {
    throw new Error(`Invalid --live-url: ${rawUrl}`);
  }
  assert.equal(parsed.protocol, "http:", "--live-url must use http:// loopback");
  assert.ok(
    parsed.hostname === "127.0.0.1" || parsed.hostname === "localhost" || parsed.hostname === "::1",
    `--live-url must be loopback, got ${parsed.hostname}`,
  );
  return parsed.origin;
}

async function httpJson(origin, token, method, route, body) {
  const headers = {
    Authorization: `Bearer ${token}`,
  };
  const init = { method, headers };
  if (body !== undefined) {
    headers["Content-Type"] = "application/json";
    init.body = JSON.stringify(body);
  }
  const res = await fetch(`${origin}${route}`, init);
  const text = await res.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {
    // leave null
  }
  return { status: res.status, text, json };
}

async function runMode3(vectors, liveUrl, tokenFile) {
  console.log("\n=== Mode 3: Live / Isolated HTTP Conformance ===");
  const origin = assertLoopbackUrl(liveUrl);
  const token = fs.readFileSync(tokenFile, "utf8").trim();
  assert.ok(token.length >= 16, "token-file must contain a valid bearer token");

  const suite = createSuite("Mode 3");
  const instanceId = `conformance_${crypto.randomBytes(8).toString("hex")}`;
  const nonceA = crypto.randomBytes(16).toString("hex");
  const nonceB = crypto.randomBytes(16).toString("hex");
  const profileKey = crypto.randomBytes(32).toString("hex");
  let activeConnId = null;
  let activeNonce = null;
  let matchingKey = null;
  let firstGeneration = null;
  let eventAcceptedForReconcile = false;

  const sessionId = deriveSessionId(profileKey, instanceId, "srv-live", "agt-live-1");
  const turnId = deriveTurnId(profileKey, sessionId, "turn-live-1");
  const nowMs = Date.now();

  try {
    await suite.check("GET /adapters/capabilities returns valid contract", async () => {
      const r = await httpJson(origin, token, "GET", "/adapters/capabilities");
      assert.equal(r.status, 200);
      assert.equal(r.json?.ok, true);
      assert.equal(r.json?.v, 1);
      assert.equal(r.json?.matching_algorithm, "hmac-sha256-tuple-v1");
      assert.match(r.json?.matching_key, HEX64_RE);
      assert.ok(Array.isArray(r.json?.supported_adapters) && r.json.supported_adapters.includes("paseo"));
      assert.equal(r.json?.overlap_policy, "conservative_standalone_on_unverified");
      matchingKey = r.json.matching_key;
    });

    await suite.check("POST /adapters/register succeeds and is idempotent", async () => {
      const r1 = await httpJson(origin, token, "POST", "/adapters/register", {
        v: 1,
        source: "paseo",
        instance_id: instanceId,
        writer_nonce: nonceA,
        capabilities: ["directory_v1", "hooks_v1"],
      });
      assert.equal(r1.status, 200);
      assert.equal(r1.json?.ok, true);
      assert.equal(r1.json?.source, "paseo");
      assert.equal(r1.json?.instance_id, instanceId);
      assert.equal(r1.json?.lease_duration_ms, 30000);
      assert.equal(r1.json?.renew_interval_ms, 10000);
      assert.equal(r1.json?.matching_key, matchingKey);
      assert.ok(typeof r1.json?.connection_id === "string" && r1.json.connection_id.length > 0);
      activeConnId = r1.json.connection_id;
      activeNonce = nonceA;
      firstGeneration = r1.json.generation;

      const r2 = await httpJson(origin, token, "POST", "/adapters/register", {
        v: 1,
        source: "paseo",
        instance_id: instanceId,
        writer_nonce: nonceA,
        capabilities: ["directory_v1", "hooks_v1"],
      });
      assert.equal(r2.status, 200);
      assert.equal(r2.json?.connection_id, activeConnId);
      assert.equal(r2.json?.generation, firstGeneration);
    });

    await suite.check("POST /adapters/register rejects competing writer_nonce with 409 writer_conflict", async () => {
      const r = await httpJson(origin, token, "POST", "/adapters/register", {
        v: 1,
        source: "paseo",
        instance_id: instanceId,
        writer_nonce: nonceB,
        capabilities: ["directory_v1", "hooks_v1"],
      });
      assert.equal(r.status, 409);
      assert.equal(r.json?.ok, false);
      assert.equal(r.json?.error, "writer_conflict");
    });

    await suite.check("GET /state and GET /health never leak matching_key, writer_nonce, or bearer token", async () => {
      for (const route of ["/state", "/health"]) {
        const r = await httpJson(origin, token, "GET", route);
        assert.equal(r.status, 200, `${route} status`);
        if (matchingKey) assert.equal(r.text.includes(matchingKey), false, `${route} leaked matching_key`);
        assert.equal(r.text.includes(nonceA), false, `${route} leaked writer_nonce`);
        assert.equal(r.text.includes(token), false, `${route} leaked bearer token`);
      }
    });

    await suite.check("POST /event v2 accepts valid Paseo event (or conservatively defers unverified overlap)", async () => {
      const r = await httpJson(origin, token, "POST", "/event", {
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: activeConnId,
        session_id: sessionId,
        turn_id: turnId,
        seq: 1,
        event_id: deriveEventId(profileKey, sessionId, turnId, "working", 1),
        occurred_at_ms: nowMs,
        state: "working",
        adapter_provider: "claude-code",
      });
      assert.equal(r.status, 200);
      assert.equal(r.json?.ok, true);
      if (r.json?.accepted === false) {
        assert.equal(r.json?.reason, "unverified_overlap_deferred_to_standalone");
      } else {
        eventAcceptedForReconcile = true;
      }
    });

    await suite.check("POST /event v2 rejects invalid source/harness pairs with 400", async () => {
      for (const pair of [
        { source: "paseo", harness: "orca" },
        { source: "hook", harness: "paseo" },
      ]) {
        const r = await httpJson(origin, token, "POST", "/event", {
          v: 2,
          type: "agent.status",
          source: pair.source,
          harness: pair.harness,
          connection_id: activeConnId,
          session_id: sessionId,
          event_id: deriveEventId(profileKey, sessionId, turnId, "bad_pair", pair.source === "paseo" ? 91 : 92),
          occurred_at_ms: nowMs + 10,
          state: "working",
        });
        assert.equal(r.status, 400, `${pair.source}/${pair.harness} status`);
        assert.equal(r.json?.error, "invalid_source_harness_pair");
      }
    });

    await suite.check("POST /event v2 rejects malformed provider_session_digest and missing connection_id", async () => {
      const badDigest = await httpJson(origin, token, "POST", "/event", {
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: activeConnId,
        session_id: sessionId,
        event_id: deriveEventId(profileKey, sessionId, turnId, "bad_digest", 93),
        occurred_at_ms: nowMs + 20,
        state: "working",
        provider_session_digest: "NOT_HEX",
      });
      assert.equal(badDigest.status, 400);

      const missingConn = await httpJson(origin, token, "POST", "/event", {
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        session_id: sessionId,
        event_id: deriveEventId(profileKey, sessionId, turnId, "no_conn", 94),
        occurred_at_ms: nowMs + 30,
        state: "working",
      });
      assert.equal(missingConn.status, 409);
      assert.equal(missingConn.json?.error, "missing_connection_id");
    });

    await suite.check("POST /adapters/renew reconciles active sessions", async () => {
      const r = await httpJson(origin, token, "POST", "/adapters/renew", {
        v: 1,
        source: "paseo",
        instance_id: instanceId,
        connection_id: activeConnId,
        writer_nonce: activeNonce,
        active_session_ids: [],
        claims: [
          {
            session_id: sessionId,
            agent_id_digest: deriveAgentIdDigest(matchingKey, instanceId, "srv-live", "agt-live-1"),
            provider: "claude-code",
            provider_session_digest: deriveProviderSessionDigest(matchingKey, "claude-code", "live-raw-sid"),
            certified: false,
          },
        ],
      });
      assert.equal(r.status, 200);
      assert.equal(r.json?.ok, true);
      assert.equal(r.json?.connection_id, activeConnId);
      assert.equal(typeof r.json?.reconciled_dropped, "number");
      if (eventAcceptedForReconcile) {
        assert.ok(r.json.reconciled_dropped >= 1, "expected accepted session to be reconciled/dropped");
      }
    });

    await suite.check("POST /adapters/release revokes lease and returns 409 lease_revoked afterwards", async () => {
      const rel = await httpJson(origin, token, "POST", "/adapters/release", {
        v: 1,
        source: "paseo",
        instance_id: instanceId,
        connection_id: activeConnId,
        writer_nonce: activeNonce,
      });
      assert.equal(rel.status, 200);
      assert.equal(rel.json?.ok, true);
      assert.equal(rel.json?.revoked, true);

      const postRenew = await httpJson(origin, token, "POST", "/adapters/renew", {
        v: 1,
        source: "paseo",
        instance_id: instanceId,
        connection_id: activeConnId,
        writer_nonce: activeNonce,
        active_session_ids: [],
        claims: [],
      });
      assert.equal(postRenew.status, 409);
      assert.equal(postRenew.json?.error, "lease_revoked");

      const postEvent = await httpJson(origin, token, "POST", "/event", {
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: activeConnId,
        session_id: sessionId,
        event_id: deriveEventId(profileKey, sessionId, turnId, "revoked", 99),
        occurred_at_ms: nowMs + 100,
        state: "working",
      });
      assert.equal(postEvent.status, 409);
      assert.equal(postEvent.json?.error, "lease_revoked");

      activeConnId = null;
      activeNonce = null;
    });

    await suite.check("POST /adapters/register after release increments generation and releases cleanly", async () => {
      const r = await httpJson(origin, token, "POST", "/adapters/register", {
        v: 1,
        source: "paseo",
        instance_id: instanceId,
        writer_nonce: nonceB,
        capabilities: ["directory_v1", "hooks_v1"],
      });
      assert.equal(r.status, 200);
      assert.ok(r.json?.generation > firstGeneration, "generation must increment after revoke");
      activeConnId = r.json.connection_id;
      activeNonce = nonceB;
    });
  } finally {
    if (activeConnId && activeNonce) {
      await httpJson(origin, token, "POST", "/adapters/release", {
        v: 1,
        source: "paseo",
        instance_id: instanceId,
        connection_id: activeConnId,
        writer_nonce: activeNonce,
      }).catch(() => {});
    }
  }

  return suite.stats();
}

// --- CLI Entry Point ---

function parseArgs(argv) {
  const opts = {
    liveUrl: null,
    tokenFile: null,
    pluginDir: path.resolve(__dirname, "../../paseo-plugin/server"),
    help: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      opts.help = true;
    } else if (arg === "--live-url" && argv[i + 1]) {
      opts.liveUrl = argv[++i];
    } else if (arg === "--token-file" && argv[i + 1]) {
      opts.tokenFile = argv[++i];
    } else if (arg === "--plugin-dir" && argv[i + 1]) {
      opts.pluginDir = path.resolve(argv[++i]);
    } else {
      throw new Error(`Unknown or incomplete argument: ${arg}`);
    }
  }
  if ((opts.liveUrl && !opts.tokenFile) || (!opts.liveUrl && opts.tokenFile)) {
    throw new Error("--live-url and --token-file must be supplied together");
  }
  return opts;
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (opts.help) {
    console.log(
      "Usage: node run-conformance.mjs [--plugin-dir <path>] [--live-url http://127.0.0.1:<port> --token-file <path>]",
    );
    return;
  }

  const vectors = JSON.parse(fs.readFileSync(VECTORS_PATH, "utf8"));
  const results = [];
  results.push(await runMode1(vectors));
  results.push(await runMode2(vectors, opts.pluginDir));
  if (opts.liveUrl && opts.tokenFile) {
    results.push(await runMode3(vectors, opts.liveUrl, opts.tokenFile));
  }

  const totalPassed = results.reduce((sum, r) => sum + r.passed, 0);
  const totalFailed = results.reduce((sum, r) => sum + r.failed, 0);
  console.log(`\nSummary: ${totalPassed} passed, ${totalFailed} failed.`);
  if (totalFailed > 0) {
    process.exitCode = 1;
  }
}

main().catch((err) => {
  console.error(`FATAL: ${err.message}`);
  process.exitCode = 1;
});
