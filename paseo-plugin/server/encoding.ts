import { createHmac, randomBytes } from "node:crypto";
import {
  chmodSync,
  closeSync,
  fstatSync,
  lstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  renameSync,
  writeFileSync,
  constants as fsConstants,
} from "node:fs";
import { join } from "node:path";
import type { ProfileIdentity } from "./types.ts";

const PROFILE_FILENAME = "profile.json";
const PROVIDER_ASCII_RE = /^[a-z0-9_-]{1,48}$/;
const HEX_KEY_RE = /^[0-9a-f]{32,128}$/i;
const INSTANCE_ID_RE = /^[a-z0-9_-]{1,128}$/;

/**
 * Canonical length-delimited UTF-8 tuple encoding matching Section 3 verbatim:
 *   segment = UTF8(String(byteLength(UTF8(s)))) + ":" + UTF8(s)
 *   join segments with single 0x00 byte.
 *
 * Preserves exact case, whitespace, and punctuation.
 */
export function canonicalTuple(parts: readonly string[]): Buffer {
  const chunks: Buffer[] = [];
  for (let i = 0; i < parts.length; i++) {
    if (i > 0) {
      chunks.push(Buffer.from([0x00]));
    }
    const raw = parts[i] ?? "";
    const valueBytes = Buffer.from(raw, "utf8");
    const prefix = Buffer.from(`${valueBytes.byteLength}:`, "utf8");
    chunks.push(prefix, valueBytes);
  }
  return Buffer.concat(chunks);
}

/**
 * Lowercase hex HMAC-SHA256 digest of the canonical length-delimited tuple.
 */
export function hmacHex(key: string, parts: readonly string[]): string {
  return createHmac("sha256", Buffer.from(key, "utf8"))
    .update(canonicalTuple(parts))
    .digest("hex");
}

/**
 * Canonical provider string per contract Section 3.
 */
export function canonicalizeProvider(provider: string | null | undefined): string | null {
  if (typeof provider !== "string") return null;
  const trimmed = provider.trim().toLowerCase();
  if (!trimmed) return null;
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
      return PROVIDER_ASCII_RE.test(trimmed) ? trimmed : null;
  }
}

export function deriveSessionId(
  profileKey: string,
  instanceId: string,
  serverId: string,
  agentId: string,
): string {
  return `paseo_s_${hmacHex(profileKey, ["session", instanceId, serverId, agentId]).slice(0, 32)}`;
}

export function deriveTurnId(
  profileKey: string,
  sessionId: string,
  nativeTurnIdOrGeneration: string,
): string {
  return `paseo_t_${hmacHex(profileKey, ["turn", sessionId, nativeTurnIdOrGeneration]).slice(0, 32)}`;
}

export function deriveEventId(
  profileKey: string,
  sessionId: string,
  turnId: string,
  transition: string,
  ordinal: number,
): string {
  return `paseo_e_${hmacHex(profileKey, ["event", sessionId, turnId, transition, String(ordinal)]).slice(0, 32)}`;
}

export function deriveAgentIdDigest(
  matchingKey: string,
  instanceId: string,
  serverId: string,
  agentId: string,
): string {
  return hmacHex(matchingKey, ["paseo-agent", instanceId, serverId, agentId]);
}

export function deriveProviderSessionDigest(
  matchingKey: string,
  provider: string,
  rawProviderSessionId: string,
): string {
  const canonical = canonicalizeProvider(provider) ?? provider.trim().toLowerCase();
  return hmacHex(matchingKey, ["provider-session", canonical, rawProviderSessionId]);
}

export function actorMapKey(serverId: string, agentId: string): string {
  return canonicalTuple([serverId, agentId]).toString("hex");
}

export function generateWriterNonce(): string {
  return randomBytes(32).toString("hex");
}

/**
 * Loads or generates a persistent per-profile random identity (instanceId + profileKey),
 * stored with 0600 permissions inside a 0700 directory. Independent of port and token path.
 */
export function loadOrCreateProfileIdentity(dataDir: string): ProfileIdentity {
  const filePath = join(dataDir, PROFILE_FILENAME);

  const existing = tryReadPrivateProfile(filePath);
  if (existing) {
    return existing;
  }

  mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  try {
    chmodSync(dataDir, 0o700);
  } catch {
    // Ignore on platforms/filesystems that reject chmod on already-owned dirs.
  }

  const created: ProfileIdentity = {
    instanceId: `paseo_inst_${randomBytes(12).toString("hex")}`,
    profileKey: randomBytes(32).toString("hex"),
  };

  const tmpPath = join(dataDir, `.${PROFILE_FILENAME}.${process.pid}.${randomBytes(6).toString("hex")}.tmp`);
  const payload = JSON.stringify(
    {
      v: 1,
      instance_id: created.instanceId,
      profile_key: created.profileKey,
    },
    null,
    2,
  ) + "\n";

  writeFileSync(tmpPath, payload, { encoding: "utf8", mode: 0o600, flag: "wx" });
  chmodSync(tmpPath, 0o600);
  renameSync(tmpPath, filePath);
  return created;
}

function tryReadPrivateProfile(filePath: string): ProfileIdentity | null {
  let lst;
  try {
    lst = lstatSync(filePath);
  } catch {
    return null;
  }
  if (!lst.isFile()) {
    return null;
  }
  const myUid = typeof process.getuid === "function" ? process.getuid() : null;
  if (myUid !== null && lst.uid !== myUid) {
    return null;
  }
  if ((lst.mode & 0o077) !== 0) {
    return null;
  }

  let fd: number;
  try {
    const flags = fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW ?? 0);
    fd = openSync(filePath, flags);
  } catch {
    return null;
  }

  try {
    const st = fstatSync(fd);
    if (!st.isFile() || st.nlink !== 1 || (myUid !== null && st.uid !== myUid) || (st.mode & 0o077) !== 0) {
      return null;
    }
    if (st.size <= 0 || st.size > 4096) {
      return null;
    }
    const raw = readFileSync(fd, "utf8");
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    const instanceId = parsed.instance_id;
    const profileKey = parsed.profile_key;
    if (
      typeof instanceId === "string" &&
      INSTANCE_ID_RE.test(instanceId) &&
      typeof profileKey === "string" &&
      HEX_KEY_RE.test(profileKey)
    ) {
      return { instanceId, profileKey };
    }
    return null;
  } catch {
    return null;
  } finally {
    closeSync(fd);
  }
}
