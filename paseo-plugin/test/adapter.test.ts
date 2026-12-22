import assert from "node:assert/strict";
import { createHmac, randomBytes } from "node:crypto";
import {
  chmodSync,
  mkdtempSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import http from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, it } from "node:test";
import contributeDefault, { createBridge, DEFAULT_STAGE_PORT, resolveConfig } from "../index.server.ts";
import { PaseoDirectory } from "../server/directory.ts";
import {
  canonicalizeProvider,
  canonicalTuple,
  deriveAgentIdDigest,
  deriveEventId,
  deriveProviderSessionDigest,
  deriveSessionId,
  deriveTurnId,
  generateWriterNonce,
  hmacHex,
  loadOrCreateProfileIdentity,
} from "../server/encoding.ts";
import { EventQueue } from "../server/queue.ts";
import { HEARTBEAT_INTERVAL_MS, PaseoReducer } from "../server/reducer.ts";
import { readValidatedToken, StageClient } from "../server/stageClient.ts";
import type {
  PaseoAgentListResult,
  PaseoAgentRecord,
  PaseoAgentUpdatePayload,
  PaseoHookContext,
  PaseoHookHandler,
  PaseoNotificationHookName,
  PaseoOwnedSubscription,
  PaseoSDK,
  PaseoServerContext,
  PaseoSubscriptionObserver,
  PaseoWorkspaceListResult,
  PaseoWorkspaceRecord,
  PaseoWorkspaceUpdatePayload,
  StageEventPayload,
} from "../server/types.ts";

interface RecordedRequest {
  method: string;
  url: string;
  headers: http.IncomingHttpHeaders;
  rawBody: string;
  json: Record<string, unknown> | null;
}

interface MockStageServer {
  port: number;
  requests: RecordedRequest[];
  events: StageEventPayload[];
  close(): Promise<void>;
  setToken(token: string): void;
  setHandler(
    fn: (req: RecordedRequest, res: http.ServerResponse) => boolean | void,
  ): void;
}

async function startMockStage(initialToken: string): Promise<MockStageServer> {
  let expectedToken = initialToken;
  let customHandler:
    | ((req: RecordedRequest, res: http.ServerResponse) => boolean | void)
    | null = null;
  let connSeq = 0;
  const requests: RecordedRequest[] = [];
  const events: StageEventPayload[] = [];
  const matchingKey = "a".repeat(64);

  const server = http.createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on("data", (chunk: Buffer) => chunks.push(chunk));
    req.on("end", () => {
      const rawBody = Buffer.concat(chunks).toString("utf8");
      let json: Record<string, unknown> | null = null;
      try {
        json = JSON.parse(rawBody) as Record<string, unknown>;
      } catch {
        json = null;
      }
      const recorded: RecordedRequest = {
        method: req.method ?? "",
        url: req.url ?? "",
        headers: req.headers,
        rawBody,
        json,
      };
      requests.push(recorded);

      if (customHandler && customHandler(recorded, res) === true) {
        return;
      }

      const auth = req.headers.authorization ?? "";
      if (auth !== `Bearer ${expectedToken}`) {
        res.writeHead(401, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: false, error: "unauthorized" }));
        return;
      }

      if (recorded.url === "/adapters/register") {
        connSeq += 1;
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(
          JSON.stringify({
            ok: true,
            v: 1,
            source: "paseo",
            instance_id: recorded.json?.instance_id,
            connection_id: `conn_${connSeq}`,
            generation: connSeq,
            lease_duration_ms: 30_000,
            renew_interval_ms: 60_000,
            server_epoch: "epoch_1",
            matching_key: matchingKey,
            supported_features: ["directory_v1", "hooks_v1", "claim_arbitration_v1"],
          }),
        );
        return;
      }

      if (recorded.url === "/adapters/renew") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(
          JSON.stringify({
            ok: true,
            connection_id: recorded.json?.connection_id,
            generation: connSeq,
            lease_duration_ms: 30_000,
            reconciled_dropped: 0,
            overlap_diagnostics: [],
          }),
        );
        return;
      }

      if (recorded.url === "/adapters/release") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: true, revoked: true, cleared_sessions: 0 }));
        return;
      }

      if (recorded.url === "/event" && recorded.json) {
        events.push(recorded.json as unknown as StageEventPayload);
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: true, accepted: true }));
        return;
      }

      res.writeHead(404, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ ok: false, error: "not_found" }));
    });
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address() as AddressInfo;

  return {
    port: address.port,
    requests,
    events,
    setToken(next: string) {
      expectedToken = next;
    },
    setHandler(fn) {
      customHandler = fn;
    },
    async close() {
      await new Promise<void>((resolve, reject) =>
        server.close((err) => (err ? reject(err) : resolve())),
      );
    },
  };
}

function makeTempEnv(): {
  dir: string;
  tokenPath: string;
  dataDir: string;
  token: string;
  cleanup: () => void;
} {
  const dir = mkdtempSync(join(tmpdir(), "paseo-plugin-test-"));
  const tokenPath = join(dir, "auth.token");
  const dataDir = join(dir, "data");
  const token = randomBytes(32).toString("hex");
  writeFileSync(tokenPath, `${token}\n`, { mode: 0o600 });
  chmodSync(tokenPath, 0o600);
  return {
    dir,
    tokenPath,
    dataDir,
    token,
    cleanup: () => rmSync(dir, { recursive: true, force: true }),
  };
}

async function waitFor(predicate: () => boolean, timeoutMs = 2000): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    if (predicate()) return;
    await new Promise((r) => setTimeout(r, 10));
  }
  assert.fail("Timed out waiting for condition");
}

function makeMockOwnedSubscription<TSnapshot>(
  snapshot: TSnapshot,
  observers: Set<PaseoSubscriptionObserver<TSnapshot>>,
  onRelease: () => void,
  subId = "sub_mock_1",
): PaseoOwnedSubscription<TSnapshot> {
  let released = false;
  return {
    get subscriptionId() {
      return released ? null : subId;
    },
    ready: Promise.resolve(snapshot),
    subscribe(observer) {
      observers.add(observer);
      observer.snapshot(snapshot);
      return () => {
        observers.delete(observer);
      };
    },
    async release() {
      if (released) return;
      released = true;
      observers.clear();
      onRelease();
    },
  };
}

function createMockPaseoSDK(initial: {
  agents?: PaseoAgentRecord[];
  workspaces?: PaseoWorkspaceRecord[];
}) {
  let agents = [...(initial.agents ?? [])];
  let workspaces = [...(initial.workspaces ?? [])];
  const agentObservers = new Set<PaseoSubscriptionObserver<PaseoAgentListResult>>();
  const wsObservers = new Set<PaseoSubscriptionObserver<PaseoWorkspaceListResult>>();
  let releaseCount = 0;
  let hostDisposed = false;
  let reqSeq = 0;

  const sdk: PaseoSDK & { dispose?: () => void } = {
    dispose() {
      hostDisposed = true;
    },
    agents: {
      async list(params) {
        reqSeq += 1;
        const result: PaseoAgentListResult = {
          requestId: `req_ag_${reqSeq}`,
          entries: agents.map((agent) => ({ agent })),
          pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
        };
        if (params?.subscribe) {
          result.subscriptionId = `sub_ag_${reqSeq}`;
          result.subscription = makeMockOwnedSubscription(
            result,
            agentObservers,
            () => {
              releaseCount += 1;
            },
            result.subscriptionId,
          );
        }
        return result;
      },
    },
    workspaces: {
      async list(params) {
        reqSeq += 1;
        const result: PaseoWorkspaceListResult = {
          requestId: `req_ws_${reqSeq}`,
          entries: [...workspaces],
          pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
        };
        if (params?.subscribe) {
          result.subscriptionId = `sub_ws_${reqSeq}`;
          result.subscription = makeMockOwnedSubscription(
            result,
            wsObservers,
            () => {
              releaseCount += 1;
            },
            result.subscriptionId,
          );
        }
        return result;
      },
    },
  };

  return {
    sdk,
    setAgents(next: PaseoAgentRecord[]) {
      agents = [...next];
    },
    setWorkspaces(next: PaseoWorkspaceRecord[]) {
      workspaces = [...next];
    },
    emitAgentUpdate(payload: PaseoAgentUpdatePayload) {
      for (const obs of agentObservers) obs.update({ type: "agent_update", payload });
    },
    emitWorkspaceUpdate(payload: PaseoWorkspaceUpdatePayload) {
      for (const obs of wsObservers) obs.update({ type: "workspace_update", payload });
    },
    getUnsubCount: () => releaseCount,
    wasHostDisposed: () => hostDisposed,
  };
}

function createMockServer(opts: {
  paseo?: PaseoSDK;
  port: number;
  tokenPath: string;
  dataDir: string;
}) {
  const registeredHooks: string[] = [];
  const removedHooks: string[] = [];
  const handlers = new Map<string, Array<(event: unknown, context: PaseoHookContext) => void | Promise<void>>>();
  const server: PaseoServerContext = {
    paseo: opts.paseo,
    addHook<K extends PaseoNotificationHookName>(name: K, handler: PaseoHookHandler<K>) {
      registeredHooks.push(name);
      const list = handlers.get(name) ?? [];
      list.push(handler as (event: unknown, context: PaseoHookContext) => void | Promise<void>);
      handlers.set(name, list);
      return () => {
        removedHooks.push(name);
      };
    },
  };
  return {
    server,
    registeredHooks,
    removedHooks,
    options: {
      settings: { port: opts.port, tokenPath: opts.tokenPath },
      dataDir: opts.dataDir,
      onDiagnostic: () => {},
    },
    async fire(hook: PaseoNotificationHookName, event: unknown, context: PaseoHookContext = {}) {
      const list = handlers.get(hook) ?? [];
      for (const fn of list) {
        await fn(event, context);
      }
    },
  };
}

describe("encoding & contract parity", () => {
  it("encodes canonical length-delimited UTF-8 tuples verbatim", () => {
    const encoded = canonicalTuple(["a:b", "é", ""]);
    const expected = Buffer.concat([
      Buffer.from("3:a:b", "utf8"),
      Buffer.from([0x00]),
      Buffer.from("2:é", "utf8"),
      Buffer.from([0x00]),
      Buffer.from("0:", "utf8"),
    ]);
    assert.deepEqual(encoded, expected);

    // Delimiter ambiguity prevention: ("a:b", "c") !== ("a", "b:c")
    assert.notDeepEqual(canonicalTuple(["a:b", "c"]), canonicalTuple(["a", "b:c"]));

    // Cross-check HMAC against raw crypto
    const key = "ab".repeat(16);
    const direct = createHmac("sha256", Buffer.from(key, "utf8"))
      .update(expected)
      .digest("hex");
    assert.equal(hmacHex(key, ["a:b", "é", ""]), direct);
  });

  it("preserves case and punctuation in session/turn/event IDs and enforces format", () => {
    const key = "f".repeat(64);
    const s1 = deriveSessionId(key, "inst_1", "srv_1", "Agent_A");
    const s2 = deriveSessionId(key, "inst_1", "srv_1", "agent_a");
    const s3 = deriveSessionId(key, "inst_1", "srv_1", "agent-a");
    assert.notEqual(s1, s2);
    assert.notEqual(s2, s3);
    assert.match(s1, /^paseo_s_[0-9a-f]{32}$/);
    assert.equal(s1.length, 40);

    const t1 = deriveTurnId(key, s1, "turn-1");
    assert.match(t1, /^paseo_t_[0-9a-f]{32}$/);
    assert.equal(t1.length, 40);

    const e1 = deriveEventId(key, s1, t1, "working", 1);
    assert.match(e1, /^paseo_e_[0-9a-f]{32}$/);
    assert.equal(e1.length, 40);

    const ad = deriveAgentIdDigest(key, "inst_1", "srv_1", "Agent_A");
    const pd = deriveProviderSessionDigest(key, "claude-code", "sess_AbC-1");
    assert.match(ad, /^[0-9a-f]{64}$/);
    assert.match(pd, /^[0-9a-f]{64}$/);
  });

  it("canonicalizes provider names strictly per Section 3", () => {
    assert.equal(canonicalizeProvider("claude"), "claude-code");
    assert.equal(canonicalizeProvider("Claude-Code"), "claude-code");
    assert.equal(canonicalizeProvider("gemini"), "gemini-cli");
    assert.equal(canonicalizeProvider("deepseek"), "deepseek-harness");
    assert.equal(canonicalizeProvider("opencode"), "opencode");
    assert.equal(canonicalizeProvider("codex"), "codex");
    assert.equal(canonicalizeProvider("cursor"), "cursor");
    assert.equal(canonicalizeProvider("antigravity"), "antigravity");
    assert.equal(canonicalizeProvider("Custom_Tool-1"), "custom_tool-1");
    assert.equal(canonicalizeProvider("bad provider!"), null);
    assert.equal(canonicalizeProvider(""), null);
  });

  it("persists 0600 profile identity independent of port and tokenPath", () => {
    const env = makeTempEnv();
    try {
      const id1 = loadOrCreateProfileIdentity(env.dataDir);
      const id2 = loadOrCreateProfileIdentity(env.dataDir);
      assert.deepEqual(id1, id2);
      const mode = statSync(join(env.dataDir, "profile.json")).mode & 0o777;
      assert.equal(mode, 0o600);
    } finally {
      env.cleanup();
    }
  });
});

describe("config resolution & hook policy", () => {
  it("resolves settings, env compatibility vars, and defaults", () => {
    assert.equal(resolveConfig(undefined, {}).port, DEFAULT_STAGE_PORT);
    assert.equal(
      resolveConfig(undefined, {
        ORCA_PET_STAGE_PORT: "20123",
        ORCA_PET_STAGE_TOKEN_PATH: "/tmp/custom.token",
      }).port,
      20123,
    );
    const explicit = resolveConfig(
      { port: 22222, tokenPath: "/tmp/override.token" },
      { ORCA_PET_STAGE_PORT: "20123", ORCA_PET_STAGE_TOKEN_PATH: "/tmp/custom.token" },
    );
    assert.equal(explicit.port, 22222);
    assert.equal(explicit.tokenPath, "/tmp/override.token");
  });

  it("default-exports contribute function returning cleanup and registers ONLY the 6 notification hooks via addHook", async () => {
    assert.equal(typeof contributeDefault, "function", "default export must be a function for Paseo 0.22.3");
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      const mock = createMockServer({ port: stage.port, tokenPath: env.tokenPath, dataDir: env.dataDir });
      const cleanup = contributeDefault(mock.server);
      assert.equal(typeof cleanup, "function", "contribute() must return a cleanup function");
      assert.deepEqual(
        [...mock.registeredHooks].sort(),
        [
          "agent.archive.after",
          "agent.close.after",
          "agent.create.after",
          "agent.permission.after",
          "agent.turn.after",
          "agent.turn.before",
        ],
      );
      assert.equal(mock.registeredHooks.includes("agent.permission.before"), false);
      assert.equal(mock.registeredHooks.includes("agent.message.before"), false);
      assert.equal(mock.registeredHooks.includes("agent.open.before"), false);
      await cleanup();
      assert.equal(mock.removedHooks.length, 6, "cleanup must remove all 6 registered hooks");
    } finally {
      await stage.close();
      env.cleanup();
    }
  });
});

describe("Paseo R (lazy) & M (eager) dual-version lifecycle", () => {
  it("R (v0.22.2/0.22.3): initializes lazily on first hook, buffers short turn, cleans up WITHOUT disposing host API", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      const paseo = createMockPaseoSDK({
        agents: [{ id: "ag-1", serverId: "srv-1", provider: "claude", status: "idle" }],
      });
      // `server.paseo` intentionally omitted (R behavior)
      const mock = createMockServer({ port: stage.port, tokenPath: env.tokenPath, dataDir: env.dataDir });
      const handle = createBridge(mock.server, mock.options);

      assert.equal(handle.isInitialized(), false);
      assert.equal(stage.requests.length, 0);

      const hookAgent = {
        id: "ag-1",
        serverId: "srv-1",
        workspaceId: null,
        parentAgentId: null,
        provider: "claude",
        background: false,
      };
      // Short turn pair arrives on R before directory snapshot finishes resolving
      await mock.fire("agent.turn.before", { agent: hookAgent, turnId: null }, { paseo: paseo.sdk });
      await mock.fire("agent.turn.after", {
        agent: hookAgent,
        turnId: null,
        outcome: { kind: "completed" },
      }, { paseo: paseo.sdk });

      assert.equal(handle.isInitialized(), true);
      await waitFor(() => stage.events.length >= 2);
      assert.equal(stage.events[0]?.state, "working");
      assert.equal(stage.events[1]?.state, "done");
      assert.equal(stage.events[1]?.outcome, "success");
      // Null turnId assigned one correlated generation across turn pair
      assert.equal(stage.events[0]?.turn_id, stage.events[1]?.turn_id);
      assert.notEqual(stage.events[0]?.event_id, stage.events[1]?.event_id);

      await handle.dispose();
      assert.equal(paseo.getUnsubCount(), 2); // agents + workspaces owned subscriptions released
      assert.equal(paseo.wasHostDisposed(), false); // NEVER dispose host API!
      assert.ok(stage.requests.some((r) => r.url === "/adapters/release"));
    } finally {
      await stage.close();
      env.cleanup();
    }
  });

  it("M (main): cold-starts immediately, emits live actors, does NOT replay historical settled turns", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      const paseo = createMockPaseoSDK({
        agents: [
          {
            id: "live-run",
            serverId: "srv-m",
            provider: "codex",
            status: "running",
            activeTurn: { turnId: "t-live", startedAt: Date.now() },
            runtimeInfo: { provider: "codex", sessionId: "codex-sess-1" },
          },
          {
            id: "settled-idle",
            serverId: "srv-m",
            provider: "claude",
            status: "idle",
            lastSettledTurnId: "t-old-done",
          },
        ],
      });
      const mock = createMockServer({
        paseo: paseo.sdk,
        port: stage.port,
        tokenPath: env.tokenPath,
        dataDir: env.dataDir,
      });
      const handle = createBridge(mock.server, mock.options);
      assert.equal(handle.isInitialized(), true);
      await waitFor(() => stage.events.length >= 1);
      assert.equal(stage.events.length, 1);
      assert.equal(stage.events[0]?.state, "working");
      assert.equal(stage.events[0]?.adapter_provider, "codex");

      // Check /adapters/renew carries active_session_ids and uncertified claim digest
      await waitFor(() => stage.requests.some((r) => r.url === "/adapters/register"));
      assert.equal(await handle.renewOnce(), true);
      const renewReq = stage.requests.find((r) => r.url === "/adapters/renew");
      assert.ok(renewReq, "Expected POST /adapters/renew request");
      const activeIds = (renewReq.json?.active_session_ids ?? []) as string[];
      assert.equal(activeIds.length, 1);
      const claims = (renewReq.json?.claims ?? []) as Array<Record<string, unknown>>;
      assert.equal(claims.length, 1);
      assert.equal(claims[0]?.provider, "codex");
      assert.equal(claims[0]?.certified, false);
      assert.match(String(claims[0]?.provider_session_digest), /^[0-9a-f]{64}$/);
      assert.match(String(claims[0]?.agent_id_digest), /^[0-9a-f]{64}$/);
      await handle.dispose();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });
});

describe("reducer semantics & canary poisoning", () => {
  it("tracks multi-permission Set<string>, cancellation -> idle/cancellation, close/resume guard, linger, heartbeat & stream disconnect", () => {
    let clock = 1_797_927_700_000;
    const emitted: StageEventPayload[] = [];
    let streamLive = true;
    const identity = { instanceId: "paseo_inst_test", profileKey: "b".repeat(64) };

    const reducer = new PaseoReducer({
      identity,
      getConnectionId: () => "conn_1",
      isWorkspaceVisible: () => true,
      isSnapshotLoaded: () => true,
      isStreamLive: () => streamLive,
      onEmit: (e) => emitted.push(e),
      now: () => clock,
    });
    reducer.setStreamLive(true);

    // Directory confirms agent with 2 simultaneous pending permissions
    reducer.onDirectorySnapshot([
      {
        serverId: "srv-1",
        agentId: "ag-perm",
        workspaceId: "ws-1",
        provider: "claude-code",
        providerSessionId: "raw-sess-secret",
        parentAgentId: "parent-1",
        parentServerId: "srv-1",
        internal: false,
        archived: false,
        background: false,
        status: "running",
        activeTurnId: "turn-1",
        activeTurnStartedAtMs: clock,
        lastSettledTurnId: null,
        pendingPermissionIds: new Set(["perm-1", "perm-2"]),
      },
    ]);
    assert.equal(emitted.at(-1)?.state, "asking");
    assert.equal(reducer.getPendingPermissionCount("srv-1", "ag-perm"), 2);
    // Parent edge kept internally in memory, NOT emitted on Phase 1 wire
    assert.deepEqual(reducer.getInternalParent("srv-1", "ag-perm"), { serverId: "srv-1", agentId: "parent-1" });
    assert.equal("parent_session_id" in (emitted.at(-1) as unknown as Record<string, unknown>), false);

    const hookAgent = {
      id: "ag-perm",
      serverId: "srv-1",
      workspaceId: "ws-1",
      parentAgentId: "parent-1",
      provider: "claude-code",
      background: false,
    };

    // Removing 1 of 2 permissions MUST stay `asking`
    const countBefore = emitted.length;
    reducer.onPermissionAfter({ agent: hookAgent, requestId: "perm-1" });
    assert.equal(reducer.getPendingPermissionCount("srv-1", "ag-perm"), 1);
    assert.equal(emitted.length, countBefore); // still asking, no flip to working!

    // Removing the 2nd permission returns to `working`
    reducer.onPermissionAfter({ agent: hookAgent, requestId: "perm-2" });
    assert.equal(emitted.at(-1)?.state, "working");

    // Heartbeat after 60s when stream is live
    clock += HEARTBEAT_INTERVAL_MS;
    reducer.emitHeartbeats();
    assert.equal(emitted.at(-1)?.state, "working");
    const afterHeartbeat = emitted.length;

    // Stream disconnects: ZERO heartbeats allowed from a dead stream
    streamLive = false;
    reducer.setStreamLive(false);
    clock += HEARTBEAT_INTERVAL_MS * 2;
    reducer.emitHeartbeats();
    assert.equal(emitted.length, afterHeartbeat);

    // Stream reconnects
    streamLive = true;
    reducer.setStreamLive(true);

    // Cancellation maps to idle/cancellation, NEVER done!
    reducer.onTurnAfter({
      agent: hookAgent,
      turnId: "turn-1",
      outcome: { kind: "canceled" },
    });
    assert.equal(emitted.at(-1)?.state, "idle");
    assert.equal(emitted.at(-1)?.outcome, "cancellation");

    // New turn completes -> done/success; immediate close within 6s linger does NOT erase done
    reducer.onTurnBefore({ agent: hookAgent, turnId: "turn-2" });
    assert.equal(emitted.at(-1)?.state, "working");
    reducer.onTurnAfter({
      agent: hookAgent,
      turnId: "turn-2",
      outcome: { kind: "completed" },
    });
    assert.equal(emitted.at(-1)?.state, "done");
    assert.equal(emitted.at(-1)?.outcome, "success");
    const countAfterDone = emitted.length;
    clock += 1_000;
    reducer.onCloseAfter({ agent: hookAgent, turnId: "turn-2" });
    assert.equal(emitted.length, countAfterDone);

    // Stale close targeting turn-2 after turn-3 started is suppressed
    reducer.onTurnBefore({ agent: hookAgent, turnId: "turn-3" });
    const countTurn3 = emitted.length;
    assert.equal(emitted.at(-1)?.state, "working");
    reducer.onCloseAfter({ agent: hookAgent, turnId: "turn-2" });
    assert.equal(emitted.length, countTurn3);

    // Replacement/rewind clears baseline without replaying old done celebrations
    const countBeforeReset = emitted.length;
    reducer.onDirectorySnapshot([], { epochReset: "replacement" });
    assert.equal(emitted.length, countBeforeReset);
  });

  it("filters internal, archived, and background agents + workspace visibility flips", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      const paseo = createMockPaseoSDK({
        workspaces: [
          { id: "ws-vis", serverId: "srv-1", background: false },
          { id: "ws-bg", serverId: "srv-1", background: true },
        ],
        agents: [
          { id: "a-internal", serverId: "srv-1", workspaceId: "ws-vis", internal: true, status: "running" },
          { id: "a-archived", serverId: "srv-1", workspaceId: "ws-vis", archivedAt: "2026-12-22T00:00:00.000Z", status: "running" },
          { id: "a-bg-agent", serverId: "srv-1", workspaceId: "ws-vis", background: true, status: "running" },
          { id: "a-bg-ws", serverId: "srv-1", workspaceId: "ws-bg", status: "running" },
          { id: "a-visible", serverId: "srv-1", workspaceId: "ws-vis", status: "running" },
        ],
      });
      const mock = createMockServer({
        paseo: paseo.sdk,
        port: stage.port,
        tokenPath: env.tokenPath,
        dataDir: env.dataDir,
      });
      const handle = createBridge(mock.server, mock.options);
      await waitFor(() => stage.events.length >= 1);
      assert.equal(stage.events.length, 1);
      assert.equal(stage.events[0]?.state, "working");

      // Workspace flips to background -> active agent transitions to idle
      paseo.emitWorkspaceUpdate({
        kind: "upsert",
        workspace: { id: "ws-vis", serverId: "srv-1", background: true },
      });
      await waitFor(() => stage.events.length >= 2);
      assert.equal(stage.events[1]?.state, "idle");
      await handle.dispose();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });

  it("multi-instance isolation & same-cwd distinct IDs", async () => {
    const env1 = makeTempEnv();
    const env2 = makeTempEnv();
    const stage = await startMockStage(env1.token);
    writeFileSync(env2.tokenPath, `${env1.token}\n`, { mode: 0o600 });
    chmodSync(env2.tokenPath, 0o600);
    try {
      const p1 = createMockPaseoSDK({
        agents: [{ id: "same-agent", serverId: "same-srv", cwd: "/tmp/shared-cwd", status: "running" }],
      });
      const p2 = createMockPaseoSDK({
        agents: [{ id: "same-agent", serverId: "same-srv", cwd: "/tmp/shared-cwd", status: "running" }],
      });
      const m1 = createMockServer({ paseo: p1.sdk, port: stage.port, tokenPath: env1.tokenPath, dataDir: env1.dataDir });
      const m2 = createMockServer({ paseo: p2.sdk, port: stage.port, tokenPath: env2.tokenPath, dataDir: env2.dataDir });
      const h1 = createBridge(m1.server, m1.options);
      const h2 = createBridge(m2.server, m2.options);
      await waitFor(() => stage.events.length >= 2);
      assert.notEqual(stage.events[0]?.session_id, stage.events[1]?.session_id);
      await h1.dispose();
      await h2.dispose();
    } finally {
      await stage.close();
      env1.cleanup();
      env2.cleanup();
    }
  });

  it("canary poisoning: zero leakage of title, cwd, metadata, prompt, error.message, summary", async () => {
    const canaries = [
      "CANARY_TITLE_8f9e2d",
      "CANARY_DISPLAY_3b4c5d",
      "CANARY_CWD_PATH_991122",
      "CANARY_METADATA_77aa88",
      "CANARY_PROMPT_TEXT_445566",
      "CANARY_ERROR_MSG_223344",
      "CANARY_SUMMARY_667788",
      "CANARY_TOOL_INPUT_112233",
      "CANARY_CLOSE_REASON_554433",
    ];
    const forbiddenKeys = [
      "title",
      "display_name",
      "cwd",
      "cwd_basename",
      "summary",
      "bot",
      "parent_session_id",
      "host_bundle",
      "host_pid",
      "metadata",
      "prompt",
      "error",
    ];

    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      const paseo = createMockPaseoSDK({
        agents: [
          {
            id: "ag-canary",
            serverId: "srv-c",
            provider: "claude",
            status: "running",
            title: canaries[0],
            displayName: canaries[1],
            cwd: `/Users/alice/${canaries[2]}`,
            metadata: { secret: canaries[3] },
            prompt: canaries[4],
            error: { message: canaries[5] },
            labels: { "paseo.parent-agent-id": "secret-parent" },
          },
        ],
      });
      const mock = createMockServer({
        paseo: paseo.sdk,
        port: stage.port,
        tokenPath: env.tokenPath,
        dataDir: env.dataDir,
      });
      const handle = createBridge(mock.server, mock.options);
      await waitFor(() => stage.events.length >= 1);

      const canaryAgent = {
        id: "ag-canary",
        serverId: "srv-c",
        workspaceId: null,
        parentAgentId: null,
        provider: "claude",
        background: false,
      };
      await mock.fire("agent.turn.before", {
        agent: canaryAgent,
        turnId: "t-c1",
        prompt: canaries[4],
        text: canaries[4],
      });
      await mock.fire("agent.permission.after", {
        agent: canaryAgent,
        requestId: "p-1",
      });
      await mock.fire("agent.turn.after", {
        agent: canaryAgent,
        turnId: "t-c1",
        outcome: { kind: "failed", message: canaries[5], error: canaries[5] },
        summary: canaries[6],
        error: canaries[5],
      });
      await mock.fire("agent.close.after", {
        agent: canaryAgent,
        reason: canaries[8],
      });
      await handle.flush();
      await waitFor(() => stage.events.some((e) => e.state === "failed"));

      // Inspect every recorded HTTP request body, URL, and headers for canaries
      for (const req of stage.requests) {
        const serialized = `${req.url}\n${JSON.stringify(req.headers)}\n${req.rawBody}`;
        for (const canary of canaries) {
          assert.equal(serialized.includes(canary), false, `Canary leaked: ${canary}`);
        }
      }
      // Inspect every /event payload for forbidden keys
      for (const ev of stage.events) {
        const obj = ev as unknown as Record<string, unknown>;
        for (const k of forbiddenKeys) {
          assert.equal(k in obj, false, `Forbidden key emitted: ${k}`);
        }
      }
      await handle.dispose();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });
});

describe("security, token validation, 401/409/200/429/5xx handling", () => {
  it("rejects symlink, world-readable, group-readable, and malformed token files", () => {
    const env = makeTempEnv();
    try {
      // Valid 0600 passes
      assert.equal(readValidatedToken(env.tokenPath).ok, true);

      // Symlink rejected
      const linkPath = join(env.dir, "link.token");
      symlinkSync(env.tokenPath, linkPath);
      assert.equal(readValidatedToken(linkPath).ok, false);

      // World-readable rejected
      chmodSync(env.tokenPath, 0o644);
      assert.equal(readValidatedToken(env.tokenPath).ok, false);

      // Group-readable rejected
      chmodSync(env.tokenPath, 0o640);
      assert.equal(readValidatedToken(env.tokenPath).ok, false);

      // Malformed / short content rejected without leaking value
      const badSecret = "TOO_SHORT_SECRET_VALUE";
      writeFileSync(env.tokenPath, badSecret, { mode: 0o600 });
      chmodSync(env.tokenPath, 0o600);
      const res = readValidatedToken(env.tokenPath);
      assert.equal(res.ok, false);
      if (!res.ok) {
        assert.equal(res.reason.includes(badSecret), false);
      }
    } finally {
      env.cleanup();
    }
  });

  it("reloads token ONCE on 401 rotation, handles 200 accepted:false, 429/5xx retry same event_id, and blocks 302 redirects", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      const client = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_sec", profileKey: "c".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => [],
        backoffBaseMs: 10,
        backoffMaxMs: 30,
      });
      assert.equal(await client.start(), true);

      // Rotate server token and update file on disk
      const nextToken = randomBytes(32).toString("hex");
      stage.setToken(nextToken);
      writeFileSync(env.tokenPath, `${nextToken}\n`, { mode: 0o600 });
      chmodSync(env.tokenPath, 0o600);

      // Enqueue event -> first attempt gets 401, reloads token once, succeeds with 200 accepted:false
      let attempt = 0;
      const seenEventIds: string[] = [];
      stage.setHandler((req, res) => {
        if (req.url === "/event") {
          if (req.headers.authorization !== `Bearer ${nextToken}`) {
            res.writeHead(401, { "Content-Type": "application/json" });
            res.end(JSON.stringify({ ok: false, error: "unauthorized" }));
            return true;
          }
          seenEventIds.push(String(req.json?.event_id));
          attempt += 1;
          if (attempt === 1) {
            res.writeHead(503, { "Content-Type": "application/json" });
            res.end(JSON.stringify({ ok: false, error: "busy" }));
            return true;
          }
          if (attempt === 2) {
            res.writeHead(429, { "Content-Type": "application/json" });
            res.end(JSON.stringify({ ok: false, error: "rate_limited" }));
            return true;
          }
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ ok: true, accepted: false, reason: "stale" }));
          return true;
        }
        return false;
      });

      const connId = client.getConnectionId()!;
      const evId = `paseo_e_${"1".repeat(32)}`;
      client.enqueue({
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: connId,
        session_id: `paseo_s_${"1".repeat(32)}`,
        turn_id: `paseo_t_${"1".repeat(32)}`,
        seq: 1,
        event_id: evId,
        occurred_at_ms: Date.now(),
        state: "working",
      });
      await waitFor(() => client.getStats().rejectedAcceptedFalse === 1, 2000);
      assert.equal(client.getStats().authReloads, 1);
      assert.ok(seenEventIds.length === 3);
      assert.ok(seenEventIds.every((id) => id === evId)); // retried exact same event_id!

      // Verify 302 redirect is blocked and never followed
      stage.setHandler((req, res) => {
        if (req.url === "/event") {
          res.writeHead(302, { Location: "http://127.0.0.1:9/evil" });
          res.end();
          return true;
        }
        return false;
      });
      client.enqueue({
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: connId,
        session_id: `paseo_s_${"2".repeat(32)}`,
        turn_id: `paseo_t_${"2".repeat(32)}`,
        seq: 1,
        event_id: `paseo_e_${"2".repeat(32)}`,
        occurred_at_ms: Date.now(),
        state: "working",
      });
      await waitFor(() => client.getStats().redirectBlocked >= 1);
      await client.shutdown();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });

  it("differentiates 409 lease_expired (re-register + resnapshot), lease_revoked, and writer_conflict", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      // 1. lease_expired -> clears old conn, re-registers, triggers resnapshot
      let resnapshots = 0;
      const clientExp = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_exp", profileKey: "d".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => {
          resnapshots += 1;
          return [];
        },
      });
      assert.equal(await clientExp.start(), true);
      const oldConn = clientExp.getConnectionId();
      stage.setHandler((req, res) => {
        if (req.url === "/event") {
          res.writeHead(409, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ ok: false, error: "lease_expired" }));
          return true;
        }
        return false;
      });
      clientExp.enqueue({
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: oldConn!,
        session_id: `paseo_s_${"3".repeat(32)}`,
        event_id: `paseo_e_${"3".repeat(32)}`,
        occurred_at_ms: Date.now(),
        state: "working",
      });
      await waitFor(() => clientExp.getStats().leaseExpired === 1 && resnapshots === 1);
      await waitFor(() => clientExp.getConnectionId() !== null && clientExp.getConnectionId() !== oldConn);
      await clientExp.shutdown();

      // 2. lease_revoked -> stops without re-registering
      let revokedCount = 0;
      const clientRev = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_rev", profileKey: "e".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => [],
        onLeaseRevoked: () => {
          revokedCount += 1;
        },
      });
      stage.setHandler(() => false);
      assert.equal(await clientRev.start(), true);
      stage.setHandler((req, res) => {
        if (req.url === "/adapters/renew") {
          res.writeHead(409, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ ok: false, error: "lease_revoked" }));
          return true;
        }
        return false;
      });
      assert.equal(await clientRev.renewOnce(), false);
      assert.equal(clientRev.getLeaseState(), "revoked");
      assert.equal(revokedCount, 1);
      assert.equal(clientRev.getStats().leaseRevoked, 1);
      await clientRev.shutdown();

      // 3. writer_conflict -> transitions to conflict and pauses
      const clientConf = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_conf", profileKey: "f".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => [],
      });
      stage.setHandler((req, res) => {
        if (req.url === "/adapters/register") {
          res.writeHead(409, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ ok: false, error: "writer_conflict" }));
          return true;
        }
        return false;
      });
      assert.equal(await clientConf.start(), false);
      assert.equal(clientConf.getLeaseState(), "conflict");
      assert.equal(clientConf.getStats().writerConflicts, 1);
      await clientConf.shutdown();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });

  it("coalesces ONLY redundant consecutive working events and preserves asking/terminal priority", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      const client = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_q", profileKey: "a".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => [],
      });
      assert.equal(await client.start(), true);
      const connId = client.getConnectionId()!;
      const sid = `paseo_s_${"9".repeat(32)}`;
      const tid = `paseo_t_${"9".repeat(32)}`;

      // Enqueue synchronously before microtask flush triggers
      client.enqueue({
        v: 2, type: "agent.status", source: "paseo", harness: "paseo",
        connection_id: connId, session_id: sid, turn_id: tid, seq: 1,
        event_id: `paseo_e_${"a".repeat(32)}`, occurred_at_ms: Date.now(), state: "working",
      });
      client.enqueue({
        v: 2, type: "agent.status", source: "paseo", harness: "paseo",
        connection_id: connId, session_id: sid, turn_id: tid, seq: 2,
        event_id: `paseo_e_${"b".repeat(32)}`, occurred_at_ms: Date.now(), state: "working",
      });
      client.enqueue({
        v: 2, type: "agent.status", source: "paseo", harness: "paseo",
        connection_id: connId, session_id: sid, turn_id: tid, seq: 3,
        event_id: `paseo_e_${"c".repeat(32)}`, occurred_at_ms: Date.now(), state: "asking",
      });
      client.enqueue({
        v: 2, type: "agent.status", source: "paseo", harness: "paseo",
        connection_id: connId, session_id: sid, turn_id: tid, seq: 4,
        event_id: `paseo_e_${"d".repeat(32)}`, occurred_at_ms: Date.now(), state: "done", outcome: "success",
      });

      // Only 1 working (coalesced seq 2) + asking (seq 3) + done (seq 4) = 3 queued
      assert.equal(client.getQueuedCount(), 3);
      await waitFor(() => stage.events.length === 3);
      assert.deepEqual(
        stage.events.map((e) => e.state),
        ["working", "asking", "done"],
      );
      assert.equal(stage.events[0]?.seq, 2);
      assert.equal(stage.events[2]?.outcome, "success");
      await client.shutdown();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });
});

describe("blind review regressions (B3, B4, B5, B6, R1, L2-TS)", () => {
  it("B3: remove during paginated list does NOT resurrect removed agent, and concurrent refreshes stay serialized", async () => {
    let observer: PaseoSubscriptionObserver<PaseoAgentListResult> | null = null;
    let releasePage2!: () => void;
    const page2Gate = new Promise<void>((resolve) => {
      releasePage2 = resolve;
    });
    const snapshots: Array<string[]> = [];

    const sdk: PaseoSDK = {
      agents: {
        async list(params) {
          if (!params?.page?.cursor) {
            const result: PaseoAgentListResult = {
              requestId: "b3_p1",
              entries: [{ agent: { id: "ag-removed", status: "running" } }],
              pageInfo: { nextCursor: "page-2", prevCursor: null, hasMore: true },
            };
            if (params?.subscribe) {
              result.subscriptionId = "sub_b3";
              result.subscription = {
                subscriptionId: "sub_b3",
                ready: Promise.resolve(result),
                subscribe: (obs) => {
                  observer = obs;
                  return () => {
                    observer = null;
                  };
                },
                release: async () => {
                  observer = null;
                },
              };
            }
            return result;
          }
          await page2Gate;
          return {
            requestId: "b3_p2",
            entries: [{ agent: { id: "ag-survivor", status: "idle" } }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
    };

    const directory = new PaseoDirectory({
      onSnapshot: (agents) => snapshots.push(agents.map((a) => a.agentId).sort()),
      onUpsert: () => {},
      onRemove: () => {},
      onEpochReset: () => {},
      onStreamStatus: () => {},
    });

    const attachPromise = directory.attachIfNeeded(sdk);
    await waitFor(() => observer !== null);

    // Receive live `remove` for page-1 agent while page 2 is still in flight
    observer!.update({ type: "agent_update", payload: { kind: "remove", agentId: "ag-removed" } });
    releasePage2();
    await attachPromise;

    assert.equal(directory.getAgent("default", "ag-removed"), null, "removed agent must not resurrect");
    assert.ok(directory.getAgent("default", "ag-survivor"), "page-2 survivor must be present");
    assert.deepEqual(snapshots, [["ag-survivor"]]);

    // Also verify concurrent refreshes are serialized (no overlapping page-1 calls)
    // and the newer refresh's snapshot wins after the earlier in-flight list completes.
    let releaseRefresh1Page2!: () => void;
    const refresh1Gate = new Promise<void>((resolve) => {
      releaseRefresh1Page2 = resolve;
    });
    let inFlightCount = 0;
    let maxInFlight = 0;
    let round = 0;
    let listCalls = 0;
    sdk.agents.list = async (params) => {
      listCalls += 1;
      inFlightCount += 1;
      maxInFlight = Math.max(maxInFlight, inFlightCount);
      try {
        if (!params?.page?.cursor) {
          round += 1;
          if (round === 1) {
            return {
              requestId: "b3_r1_p1",
              entries: [{ agent: { id: "ag-stale", status: "running" } }],
              pageInfo: { nextCursor: "r2", prevCursor: null, hasMore: true },
            };
          }
          return {
            requestId: "b3_r2_p1",
            entries: [{ agent: { id: "ag-fresh", status: "running" } }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        }
        await refresh1Gate;
        return {
          requestId: "b3_r1_p2",
          entries: [{ agent: { id: "ag-survivor", status: "idle" } }],
          pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
        };
      } finally {
        inFlightCount -= 1;
      }
    };

    const r1 = directory.refreshAgentsHint();
    const r2 = directory.refreshAgentsHint();
    await waitFor(() => listCalls >= 2);
    observer!.update({ type: "agent_update", payload: { kind: "remove", agentId: "ag-stale" } });
    releaseRefresh1Page2();
    await Promise.all([r1, r2]);
    assert.equal(maxInFlight, 1, "concurrent refreshes must be serialized");
    assert.equal(round, 2, "coalesced follow-up refresh must execute after round 1");
    assert.equal(directory.getAgent("default", "ag-stale"), null);
    assert.ok(directory.getAgent("default", "ag-fresh"));
    directory.dispose();
  });

  it("B4: disconnected stream followed by one-shot list() does NOT re-enable heartbeats", async () => {
    let clock = 1_797_927_700_000;
    const emitted: StageEventPayload[] = [];
    let observer: PaseoSubscriptionObserver<PaseoAgentListResult> | null = null;
    const statusHistory: boolean[] = [];

    const sdkWithSub: PaseoSDK = {
      agents: {
        async list(params) {
          const result: PaseoAgentListResult = {
            requestId: "b4_r1",
            entries: [{ agent: { id: "ag-1", serverId: "srv-1", status: "running", activeTurn: { turnId: "t-1" } } }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
          if (params?.subscribe) {
            result.subscriptionId = "sub_b4";
            result.subscription = {
              subscriptionId: "sub_b4",
              ready: Promise.resolve(result),
              subscribe: (obs) => {
                observer = obs;
                return () => {
                  observer = null;
                };
              },
              release: async () => {
                observer = null;
              },
            };
          }
          return result;
        },
      },
    };

    let dir!: PaseoDirectory;
    const reducer = new PaseoReducer({
      identity: { instanceId: "paseo_inst_b4", profileKey: "b".repeat(64) },
      getConnectionId: () => "conn_b4",
      isWorkspaceVisible: (s, w) => dir.isWorkspaceVisible(s, w),
      isSnapshotLoaded: () => dir.isSnapshotLoaded(),
      isStreamLive: () => dir.isStreamConnected(),
      onEmit: (ev) => emitted.push(ev),
      now: () => clock,
    });
    dir = new PaseoDirectory({
      onSnapshot: (agents, meta) => reducer.onDirectorySnapshot(agents, meta),
      onUpsert: (a) => reducer.onDirectoryUpsert(a),
      onRemove: (s, id) => reducer.onDirectoryRemove(s, id),
      onEpochReset: (k) => reducer.onEpochReset(k),
      onStreamStatus: (live) => {
        statusHistory.push(live);
        reducer.setStreamLive(live);
      },
    });

    await dir.attachIfNeeded(sdkWithSub);
    assert.equal(dir.isStreamConnected(), true);
    assert.equal(emitted.length, 1);

    // Stream errors/disconnects
    observer!.error?.(new Error("stream_lost"));
    assert.equal(dir.isStreamConnected(), false);

    // One-shot refresh succeeds WITHOUT subscription reconnect -> MUST stay disconnected!
    await dir.refreshAgentsHint();
    assert.equal(dir.isStreamConnected(), false, "one-shot list after disconnect must not mark stream live");
    const countAfterHint = emitted.length;
    clock += HEARTBEAT_INTERVAL_MS * 2;
    reducer.emitHeartbeats();
    assert.equal(emitted.length, countAfterHint, "no heartbeat allowed after disconnect + one-shot list");
    dir.dispose();

    // Bare list() with NO subscription at all MUST leave isStreamConnected() === false
    const bareSdk: PaseoSDK = {
      agents: {
        async list() {
          return {
            requestId: "b4_bare",
            entries: [{ agent: { id: "ag-bare", serverId: "srv-1", status: "running" } }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
    };
    const bareDir = new PaseoDirectory({
      onSnapshot: () => {},
      onUpsert: () => {},
      onRemove: () => {},
      onEpochReset: () => {},
      onStreamStatus: () => {},
    });
    await bareDir.attachIfNeeded(bareSdk);
    assert.equal(bareDir.hasActiveSubscription(), false);
    assert.equal(bareDir.isStreamConnected(), false, "bare list without subscription must stay false");
    bareDir.dispose();
  });

  it("B5: shutdown() while register is in flight discards late registration, never restarts renew timer, and releases late connection_id", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      let releaseRegister!: () => void;
      let registerStarted!: () => void;
      const registerStartedPromise = new Promise<void>((resolve) => {
        registerStarted = resolve;
      });
      const registerGate = new Promise<void>((resolve) => {
        releaseRegister = resolve;
      });
      const releasedConnIds: string[] = [];

      stage.setHandler((req, res) => {
        if (req.url === "/adapters/register") {
          registerStarted();
          void registerGate.then(() => {
            res.writeHead(200, { "Content-Type": "application/json" });
            res.end(
              JSON.stringify({
                ok: true,
                v: 1,
                source: "paseo",
                instance_id: req.json?.instance_id,
                connection_id: "conn_late_b5",
                generation: 1,
                lease_duration_ms: 30_000,
                renew_interval_ms: 1000,
                server_epoch: "epoch_1",
                matching_key: "a".repeat(64),
              }),
            );
          });
          return true;
        }
        if (req.url === "/adapters/release") {
          releasedConnIds.push(String(req.json?.connection_id ?? ""));
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ ok: true, revoked: true, cleared_sessions: 0 }));
          return true;
        }
        return false;
      });

      const client = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_b5", profileKey: "b".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => [],
        renewIntervalMs: 1000,
      });

      const startPromise = client.start();
      await registerStartedPromise;
      await client.shutdown();
      releaseRegister();
      const started = await startPromise;

      assert.equal(started, false);
      assert.equal(client.getLeaseState(), "stopped");
      assert.equal(client.getConnectionId(), null);
      assert.equal((client as unknown as { renewTimer: unknown }).renewTimer, null, "renewTimer must stay null after shutdown");
      await waitFor(() => releasedConnIds.includes("conn_late_b5"));

      // Also verify an in-flight renew returning 409 lease_expired after shutdown does NOT re-register
      const registerCountBefore = stage.requests.filter((r) => r.url === "/adapters/register").length;
      const client2 = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_b5_renew", profileKey: "c".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => [],
      });
      let renewStarted!: () => void;
      const renewStartedPromise = new Promise<void>((resolve) => {
        renewStarted = resolve;
      });
      let releaseRenew!: () => void;
      const renewGate = new Promise<void>((resolve) => {
        releaseRenew = resolve;
      });
      stage.setHandler((req, res) => {
        if (req.url === "/adapters/renew") {
          renewStarted();
          void renewGate.then(() => {
            res.writeHead(409, { "Content-Type": "application/json" });
            res.end(JSON.stringify({ ok: false, error: "lease_expired" }));
          });
          return true;
        }
        return false;
      });
      assert.equal(await client2.start(), true);
      const renewPromise = client2.renewOnce();
      await renewStartedPromise;
      await client2.shutdown();
      releaseRenew();
      assert.equal(await renewPromise, false);
      await new Promise((r) => setTimeout(r, 30));
      assert.equal(client2.getLeaseState(), "stopped");
      const registerCountAfter = stage.requests.filter((r) => r.url === "/adapters/register").length;
      assert.equal(registerCountAfter, registerCountBefore + 1, "late renew 409 must not trigger re-register after shutdown");
    } finally {
      await stage.close();
      env.cleanup();
    }
  });

  it("B6: blocking head + enqueueing 32 more asking items sends 1..33 without dropping item 2", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    try {
      let releaseFirst!: () => void;
      let firstArrived!: () => void;
      const firstArrivedPromise = new Promise<void>((resolve) => {
        firstArrived = resolve;
      });
      const firstGate = new Promise<void>((resolve) => {
        releaseFirst = resolve;
      });
      const receivedSeqs: number[] = [];

      stage.setHandler((req, res) => {
        if (req.url === "/event" && req.json) {
          const seq = Number(req.json.seq);
          receivedSeqs.push(seq);
          if (seq === 1) {
            firstArrived();
            void firstGate.then(() => {
              res.writeHead(200, { "Content-Type": "application/json" });
              res.end(JSON.stringify({ ok: true, accepted: true }));
            });
            return true;
          }
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ ok: true, accepted: true }));
          return true;
        }
        return false;
      });

      const client = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_b6", profileKey: "d".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => [],
      });
      assert.equal(await client.start(), true);
      const connId = client.getConnectionId()!;
      const sid = `paseo_s_${"6".repeat(32)}`;
      const tid = `paseo_t_${"6".repeat(32)}`;

      const makeEvent = (seq: number): StageEventPayload => ({
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: connId,
        session_id: sid,
        turn_id: tid,
        seq,
        event_id: `paseo_e_${seq.toString(16).padStart(32, "0")}`,
        occurred_at_ms: Date.now() + seq,
        state: "asking",
      });

      // Enqueue item #1 and block while it is in flight
      client.enqueue(makeEvent(1));
      await firstArrivedPromise;

      // Enqueue 32 more asking items (2..33) while #1 is in flight -> fills pending queue to 32 with ZERO drops
      for (let seq = 2; seq <= 33; seq++) {
        client.enqueue(makeEvent(seq));
      }
      assert.equal(client.getStats().overflowDrops, 0, "in-flight head must not cause overflow drop at 32 pending");

      releaseFirst();
      await waitFor(() => receivedSeqs.length === 33, 3000);
      assert.deepEqual(
        receivedSeqs,
        Array.from({ length: 33 }, (_, i) => i + 1),
        "must send 1, 2, ..., 33 without silently dropping item 2",
      );
      await client.shutdown();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });

  it("L2-TS: EventQueue isolates inFlight on overflow and preserves retry event_id without dropping neighbors", () => {
    const q = new EventQueue({ maxPerActor: 2, maxGlobal: 4 });
    const sid = `paseo_s_${"7".repeat(32)}`;
    const makeEv = (seq: number, state: "working" | "asking"): StageEventPayload => ({
      v: 2,
      type: "agent.status",
      source: "paseo",
      harness: "paseo",
      connection_id: "conn_q",
      session_id: sid,
      event_id: `paseo_e_${seq.toString(16).padStart(32, "0")}`,
      occurred_at_ms: 1000 + seq,
      seq,
      state,
    });

    assert.equal(q.enqueue(makeEv(1, "asking")).overflowDrops, 0);
    const inFlight = q.takeNext()!;
    assert.equal(inFlight.payload.seq, 1);

    // Enqueue 3 more while #1 is in flight with maxPerActor=2 -> pending evicts #2 once (NOT #1)
    assert.equal(q.enqueue(makeEv(2, "asking")).overflowDrops, 0);
    assert.equal(q.enqueue(makeEv(3, "asking")).overflowDrops, 0);
    assert.equal(q.enqueue(makeEv(4, "asking")).overflowDrops, 1);

    // Retry exact in-flight item #1 preserves event_id and neighbors #3 and #4
    assert.equal(q.requeueInFlightForRetry(inFlight), true);
    assert.equal(q.completeInFlight(inFlight), false);
    const retry = q.takeNext()!;
    assert.equal(retry.payload.event_id, inFlight.payload.event_id);
    assert.equal(q.completeInFlight(retry), true);
    const n3 = q.takeNext()!;
    assert.equal(n3.payload.seq, 3);
    assert.equal(q.completeInFlight(n3), true);
    const n4 = q.takeNext()!;
    assert.equal(n4.payload.seq, 4);
    assert.equal(q.completeInFlight(n4), true);
    assert.equal(q.isEmpty(), true);
  });

  it("R1: transient initial SDK failure causes zero unhandledRejections, cleans partial subscriptions, and recovers on backoff", async () => {
    const unhandled: unknown[] = [];
    const onUnhandled = (reason: unknown) => {
      unhandled.push(reason);
    };
    process.on("unhandledRejection", onUnhandled);

    try {
      let wsUnsubCount = 0;
      let agentAttempt = 0;
      const seenAgents: string[] = [];
      let streamLive = false;

      const sdk: PaseoSDK = {
        workspaces: {
          async list(params) {
            const result: PaseoWorkspaceListResult = {
              requestId: "r1_ws",
              entries: [{ id: "ws-1", serverId: "srv-1", background: false }],
              pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
            };
            if (params?.subscribe) {
              result.subscriptionId = "sub_r1_ws";
              result.subscription = makeMockOwnedSubscription(result, new Set(), () => {
                wsUnsubCount += 1;
              });
            }
            return result;
          },
        },
        agents: {
          async list(params) {
            agentAttempt += 1;
            if (agentAttempt === 1) {
              throw new Error("SYNTHETIC_SECRET_SDK_BOOM");
            }
            if (agentAttempt === 3) {
              throw new Error("SYNTHETIC_HINT_BOOM");
            }
            const result: PaseoAgentListResult = {
              requestId: `r1_ag_${agentAttempt}`,
              entries: [{ agent: { id: "ag-recovered", serverId: "srv-1", workspaceId: "ws-1", status: "running" } }],
              pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
            };
            if (params?.subscribe) {
              result.subscriptionId = `sub_r1_ag_${agentAttempt}`;
              result.subscription = makeMockOwnedSubscription(result, new Set(), () => {});
            }
            return result;
          },
        },
      };

      const directory = new PaseoDirectory(
        {
          onSnapshot: (agents) => seenAgents.push(...agents.map((a) => a.agentId)),
          onUpsert: () => {},
          onRemove: () => {},
          onEpochReset: () => {},
          onStreamStatus: (live) => {
            streamLive = live;
          },
        },
        { reconnectBaseMs: 15, reconnectMaxMs: 40, random: () => 0.5 },
      );

      await directory.attachIfNeeded(sdk);
      assert.equal(wsUnsubCount, 1, "partial workspace subscription must be cleaned up on init failure");
      assert.equal(streamLive, false);
      assert.equal(directory.getErrorCount() >= 1, true);

      // Wait for bounded backoff retry to recover cleanly
      await waitFor(() => seenAgents.includes("ag-recovered") && streamLive === true, 1500);
      assert.equal(agentAttempt >= 2, true);

      // Subsequent failing hint must not throw unhandledRejection and stops stream until retry recovers
      await directory.refreshAgentsHint();
      assert.equal(streamLive, false);
      await waitFor(() => streamLive === true, 1500);

      directory.dispose();
      await new Promise((r) => setTimeout(r, 30));
      assert.equal(unhandled.length, 0, "must produce zero unhandledRejection events");
    } finally {
      process.off("unhandledRejection", onUnhandled);
    }
  });
});

describe("round 2 blind review regressions (N1, N2, N3, N4, N5, S2, T3)", () => {
  it("N1: 6 consecutive 409 session_owner_conflict responses cause zero re-registrations and deliver other actors", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    let registerCalls = 0;
    let conflictCount = 0;
    const deliveredActors: string[] = [];
    const conflictSid = `paseo_s_${"a".repeat(32)}`;
    const healthySid = `paseo_s_${"b".repeat(32)}`;

    try {
      stage.setHandler((req, res) => {
        if (req.url === "/adapters/register") {
          registerCalls += 1;
          return false;
        }
        if (req.url === "/event") {
          const sid = req.json?.session_id;
          if (sid === conflictSid) {
            conflictCount += 1;
            res.writeHead(409, { "Content-Type": "application/json" });
            res.end(JSON.stringify({ ok: false, error: "session_owner_conflict" }));
            return true;
          }
          if (typeof sid === "string") {
            deliveredActors.push(sid);
          }
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ ok: true, accepted: true }));
          return true;
        }
        return false;
      });

      const client = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_n1", profileKey: "1".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => [],
      });
      assert.equal(await client.start(), true);
      const connId = client.getConnectionId()!;

      const makeEvent = (sid: string, seq: number, state: StageEventPayload["state"]): StageEventPayload => ({
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: connId,
        session_id: sid,
        turn_id: `paseo_t_${seq.toString(16).padStart(32, "0")}`,
        seq,
        event_id: `paseo_e_${sid.slice(-2)}${seq.toString(16).padStart(30, "0")}`,
        occurred_at_ms: Date.now() + seq,
        state,
      });

      for (let i = 1; i <= 6; i++) {
        client.enqueue(makeEvent(conflictSid, i, "asking"));
      }
      client.enqueue(makeEvent(healthySid, 7, "working"));

      await waitFor(() => conflictCount === 6 && deliveredActors.length === 1, 3000);
      assert.equal(registerCalls, 1, "session_owner_conflict must NEVER trigger re-registration");
      assert.equal(client.getStats().sessionOwnerConflicts, 6);
      assert.equal(client.getStats().leaseExpired, 0);
      assert.equal(client.getConnectionId(), connId, "lease must remain alive");
      assert.deepEqual(deliveredActors, [healthySid]);
      await client.shutdown();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });

  it("N2: global eviction of actor 0's sole pending working item never detaches done terminal or stalls hasPending", () => {
    const q = new EventQueue({ maxPerActor: 32, maxGlobal: 256 });
    const makeEvt = (actorIdx: number, seq: number, state: StageEventPayload["state"]): StageEventPayload => ({
      v: 2,
      type: "agent.status",
      source: "paseo",
      harness: "paseo",
      connection_id: "conn_n2",
      session_id: `paseo_s_${actorIdx.toString(16).padStart(32, "0")}`,
      turn_id: `paseo_t_${actorIdx.toString(16).padStart(32, "0")}`,
      seq,
      event_id: `paseo_e_${actorIdx.toString(16).padStart(16, "0")}${seq.toString(16).padStart(16, "0")}`,
      occurred_at_ms: 1_000 + seq,
      state,
      ...(state === "done" ? { outcome: "success" as const } : {}),
    });

    q.enqueue(makeEvt(0, 1, "working"));
    for (let i = 1; i < 256; i++) {
      q.enqueue(makeEvt(i, 1, "asking"));
    }
    assert.equal(q.size(), 256);

    // Enqueue done for actor 0 -> global eviction deletes actor 0's sole working item first.
    const res = q.enqueue(makeEvt(0, 2, "done"));
    assert.equal(res.overflowDrops, 1);
    assert.equal(q.size(), 256);

    const drained: StageEventPayload[] = [];
    while (q.hasPending()) {
      const next = q.takeNext();
      assert.ok(next, "takeNext() must never return null while hasPending() is true");
      drained.push(next.payload);
      assert.equal(q.completeInFlight(next), true);
    }

    assert.equal(drained.length, 256);
    assert.equal(q.size(), 0);
    assert.equal(q.hasPending(), false);
    const actor0Done = drained.find(
      (e) => e.session_id === `paseo_s_${"0".repeat(32)}` && e.state === "done",
    );
    assert.ok(actor0Done, "actor 0 terminal done event must NOT be lost on global eviction");
  });

  it("N3: overflow resnapshot recovery item flushes automatically with zero extra external trigger", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    let firstArrived!: () => void;
    const firstArrivedPromise = new Promise<void>((r) => {
      firstArrived = r;
    });
    let releaseFirst!: () => void;
    const firstGate = new Promise<void>((r) => {
      releaseFirst = r;
    });
    const receivedSeqs: number[] = [];
    let resnapshotTriggered = 0;

    try {
      stage.setHandler((req, res) => {
        if (req.url === "/event") {
          const seq = Number(req.json?.seq ?? 0);
          receivedSeqs.push(seq);
          if (seq === 1) {
            firstArrived();
            void firstGate.then(() => {
              res.writeHead(200, { "Content-Type": "application/json" });
              res.end(JSON.stringify({ ok: true, accepted: true }));
            });
            return true;
          }
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ ok: true, accepted: true }));
          return true;
        }
        return false;
      });

      const sid = `paseo_s_${"c".repeat(32)}`;
      let connId = "";
      const makeEvent = (seq: number): StageEventPayload => ({
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: connId,
        session_id: sid,
        turn_id: `paseo_t_${"c".repeat(32)}`,
        seq,
        event_id: `paseo_e_${seq.toString(16).padStart(32, "0")}`,
        occurred_at_ms: Date.now() + seq,
        state: "asking",
      });

      const client = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity: { instanceId: "paseo_inst_n3", profileKey: "3".repeat(64) },
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => {
          resnapshotTriggered += 1;
          return [makeEvent(999)];
        },
      });
      assert.equal(await client.start(), true);
      connId = client.getConnectionId()!;

      client.enqueue(makeEvent(1));
      await firstArrivedPromise;

      // 33 pending asking items -> 1 overflow drop -> triggers resnapshot after flush.
      for (let seq = 2; seq <= 34; seq++) {
        client.enqueue(makeEvent(seq));
      }
      assert.equal(client.getStats().overflowDrops, 1);

      releaseFirst();
      await waitFor(() => resnapshotTriggered === 1 && receivedSeqs.includes(999), 3000);
      assert.equal(receivedSeqs.at(-1), 999);
      await client.shutdown();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });

  it("N4: synchronous error callback inside subscription.subscribe() is not overwritten", async () => {
    let streamStatus = true;
    const sdk: PaseoSDK = {
      workspaces: {
        async list() {
          return {
            requestId: "n4_ws",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
      agents: {
        async list(params) {
          const result: PaseoAgentListResult = {
            requestId: "n4_ag",
            entries: [{ agent: { id: "ag-1", serverId: "srv-1", status: "running" } }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
          if (params?.subscribe) {
            result.subscriptionId = "sub_n4";
            result.subscription = {
              subscriptionId: "sub_n4",
              ready: Promise.resolve(result),
              subscribe: (obs) => {
                obs.error?.(new Error("sync_disconnect"));
                return () => {};
              },
              release: async () => {},
            };
          }
          return result;
        },
      },
    };

    const directory = new PaseoDirectory({
      onSnapshot: () => {},
      onUpsert: () => {},
      onRemove: () => {},
      onEpochReset: () => {},
      onStreamStatus: (live) => {
        streamStatus = live;
      },
    });

    await directory.attachIfNeeded(sdk);
    assert.equal(directory.isStreamConnected(), false, "synchronous disconnected must keep streamConnected=false");
    assert.equal(streamStatus, false);
    assert.equal(directory.hasActiveSubscription(), false, "synchronous error tears down dead subscription for controlled rebuild");
    directory.dispose();
  });

  it("N5: concurrent plain refreshAgentsHint never masks a failed subscribe bootstrap", async () => {
    let rejectFirstSubscribe!: (err: Error) => void;
    let firstSubscribeStarted!: () => void;
    const firstSubscribeStartedPromise = new Promise<void>((r) => {
      firstSubscribeStarted = r;
    });
    let agentListCalls = 0;
    let subscribeCalls = 0;

    const sdk: PaseoSDK = {
      workspaces: {
        async list() {
          return {
            requestId: "n5_ws",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
      agents: {
        async list(params) {
          agentListCalls += 1;
          if (params?.subscribe) {
            subscribeCalls += 1;
            if (subscribeCalls === 1) {
              firstSubscribeStarted();
              return await new Promise((_, reject) => {
                rejectFirstSubscribe = reject;
              });
            }
            const result: PaseoAgentListResult = {
              requestId: `n5_ag_${subscribeCalls}`,
              entries: [{ agent: { id: "ag-ok", serverId: "srv-1", status: "running" } }],
              pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
            };
            result.subscriptionId = `sub_n5_${subscribeCalls}`;
            result.subscription = makeMockOwnedSubscription(result, new Set(), () => {});
            return result;
          }
          // Concurrent plain hint list succeeds immediately.
          return {
            requestId: "n5_hint",
            entries: [{ agent: { id: "ag-hint", serverId: "srv-1", status: "running" } }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
    };

    const directory = new PaseoDirectory(
      {
        onSnapshot: () => {},
        onUpsert: () => {},
        onRemove: () => {},
        onEpochReset: () => {},
        onStreamStatus: () => {},
      },
      { reconnectBaseMs: 15, reconnectMaxMs: 40, random: () => 0.5 },
    );

    const initPromise = directory.attachIfNeeded(sdk);
    await firstSubscribeStartedPromise;

    // Fire concurrent plain hint while initial subscribe list is still pending.
    const hintPromise = directory.refreshAgentsHint();
    rejectFirstSubscribe(new Error("BOOTSTRAP_SUB_FAIL"));

    await Promise.all([initPromise, hintPromise]);
    assert.equal(directory.hasActiveSubscription(), false, "failed subscribe must leave hasActiveSubscription=false");
    assert.equal(directory.isStreamConnected(), false);

    // Backoff resubscribe must recover cleanly.
    await waitFor(
      () => directory.hasActiveSubscription() === true && directory.isStreamConnected() === true,
      1500,
    );
    assert.equal(subscribeCalls >= 2, true);
    assert.equal(agentListCalls >= 2, true);
    directory.dispose();
  });

  it("S2: coalesces 10,000 duplicate remove deltas to size 1 and bounds overflow (>2048 distinct actors)", async () => {
    let observer: PaseoSubscriptionObserver<PaseoAgentListResult> | null = null;
    let releasePage2!: () => void;
    let page2Started!: () => void;
    const page2StartedPromise = new Promise<void>((r) => {
      page2Started = r;
    });
    let fetchCount = 0;

    const sdk: PaseoSDK = {
      workspaces: {
        async list() {
          return {
            requestId: "s2_ws",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
      agents: {
        async list(params) {
          if (!params?.page?.cursor) {
            fetchCount += 1;
            if (fetchCount === 1) {
              const result: PaseoAgentListResult = {
                requestId: "s2_p1",
                entries: [{ agent: { id: "ag-target", status: "running" } }],
                pageInfo: { nextCursor: "page-2", prevCursor: null, hasMore: true },
              };
              if (params?.subscribe) {
                result.subscriptionId = "sub_s2";
                result.subscription = {
                  subscriptionId: "sub_s2",
                  ready: Promise.resolve(result),
                  subscribe: (obs) => {
                    observer = obs;
                    return () => {};
                  },
                  release: async () => {},
                };
              }
              return result;
            }
            return {
              requestId: "s2_refetch",
              entries: [{ agent: { id: "ag-refetched", status: "running" } }],
              pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
            };
          }
          page2Started();
          await new Promise<void>((r) => {
            releasePage2 = r;
          });
          return {
            requestId: "s2_p2",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
    };

    const directory = new PaseoDirectory({
      onSnapshot: () => {},
      onUpsert: () => {},
      onRemove: () => {},
      onEpochReset: () => {},
      onStreamStatus: () => {},
    });

    const initPromise = directory.attachIfNeeded(sdk);
    await page2StartedPromise;
    assert.ok(observer);

    // 1. 10,000 duplicate remove deltas for the same actor stay coalesced at size 1.
    for (let i = 0; i < 10_000; i++) {
      observer.update({ type: "agent_update", payload: { kind: "remove", agentId: "ag-target" } });
    }
    assert.equal(directory.getAgentDeltaBufferSize(), 1, "duplicate deltas must coalesce per entity key");

    // 2. Exceeding 2048 distinct actors invalidates buffer, clears it, and triggers one clean refetch.
    const errorsBefore = directory.getErrorCount();
    for (let i = 0; i < 2_050; i++) {
      observer.update({ type: "agent_update", payload: { kind: "remove", agentId: `ag-flood-${i}` } });
    }
    assert.equal(directory.getAgentDeltaBufferSize() <= 2048, true, "delta buffer must stay bounded");
    assert.equal(directory.getErrorCount() > errorsBefore, true, "overflow must increment error count");

    releasePage2();
    await initPromise;
    await waitFor(() => directory.getAgent("default", "ag-refetched") !== null, 1500);
    assert.equal(directory.getAgentDeltaBufferSize(), 0);
    directory.dispose();
  });
});

describe("round 3 final blind review regressions (F1, F3, F4, F5, F6)", () => {
  it("F1/F6: 257 active running agents via real PaseoReducer + StageClient + EventQueue deliver all 257 IDs with zero infinite loop", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    const seenSessionIds = new Set<string>();
    let totalEventPosts = 0;
    const hardLimit = 900; // Finite upper bound (normal batched recovery takes ~513 posts).

    try {
      stage.setHandler((req, res) => {
        if (req.url === "/event") {
          totalEventPosts += 1;
          if (totalEventPosts > hardLimit) {
            res.writeHead(500, { "Content-Type": "application/json" });
            res.end(JSON.stringify({ ok: false, error: "loop_guard_tripped" }));
            return true;
          }
          const sid = req.json?.session_id;
          if (typeof sid === "string") {
            seenSessionIds.add(sid);
          }
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ ok: true, accepted: true }));
          return true;
        }
        return false;
      });

      const identity = { instanceId: "paseo_inst_f1", profileKey: "f".repeat(64) };
      let reducer!: PaseoReducer;
      const client = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity,
        writerNonce: generateWriterNonce(),
        getActiveSessionIds: () => reducer.getActiveSessionIds(),
        getClaims: (mk) => reducer.getClaims(mk),
        getResnapshotEvents: () => reducer.buildResnapshotEvents(),
      });

      reducer = new PaseoReducer({
        identity,
        getConnectionId: () => client.getConnectionId(),
        isWorkspaceVisible: () => true,
        isSnapshotLoaded: () => true,
        isStreamLive: () => true,
        onEmit: (event) => client.enqueue(event),
      });
      reducer.setStreamLive(true);

      assert.equal(await client.start(), true);

      const agents = Array.from({ length: 257 }, (_, i) => ({
        serverId: "srv-1",
        agentId: `ag-${i}`,
        workspaceId: "ws-1",
        provider: "claude-code",
        providerSessionId: `ps-${i}`,
        parentAgentId: null,
        parentServerId: null,
        internal: false,
        archived: false,
        background: false,
        status: "running",
        activeTurnId: `turn-${i}`,
        activeTurnStartedAtMs: Date.now(),
        lastSettledTurnId: null,
        pendingPermissionIds: new Set<string>(),
      }));

      reducer.onDirectorySnapshot(agents);
      await waitFor(() => seenSessionIds.size === 257, 5000);
      // Let any stray resnapshot/flush microtasks settle, then verify no infinite loop.
      await new Promise((r) => setTimeout(r, 80));

      assert.equal(seenSessionIds.size, 257, "ALL 257 unique active sessions must arrive");
      assert.equal(totalEventPosts <= hardLimit, true, `unexpected storm: ${totalEventPosts} posts`);
      assert.equal(client.getStats().resnapshots, 1, "should recover in exactly one batched resnapshot pass");
      assert.equal(client.getStats().overflowDrops, 1, "initial 257th insert triggers exactly one overflow drop");
      await client.shutdown();
    } finally {
      await stage.close();
      env.cleanup();
    }
  });

  it("F3: 500 concurrent refreshAgentsHint calls coalesce onto O(1) single pending batch and settle cleanly", async () => {
    let releaseFirst!: () => void;
    let firstStarted!: () => void;
    const firstStartedPromise = new Promise<void>((r) => {
      firstStarted = r;
    });
    let listCalls = 0;

    const sdk: PaseoSDK = {
      workspaces: {
        async list() {
          return {
            requestId: "f3_ws",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
      agents: {
        async list() {
          listCalls += 1;
          if (listCalls === 1) {
            firstStarted();
            await new Promise<void>((r) => {
              releaseFirst = r;
            });
          }
          return {
            requestId: `f3_ag_${listCalls}`,
            entries: [{ agent: { id: "ag-1", serverId: "srv-1", status: "running" } }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
    };

    const directory = new PaseoDirectory({
      onSnapshot: () => {},
      onUpsert: () => {},
      onRemove: () => {},
      onEpochReset: () => {},
      onStreamStatus: () => {},
    });

    const initPromise = directory.attachIfNeeded(sdk);
    await firstStartedPromise;

    const hintPromises = Array.from({ length: 500 }, () => directory.refreshAgentsHint());
    assert.equal(directory.getPendingRefreshBatchCount(), 1, "500 concurrent hints must coalesce into 1 batch");

    releaseFirst();
    await Promise.all([initPromise, ...hintPromises]);
    assert.equal(directory.getPendingRefreshBatchCount(), 0);
    assert.equal(listCalls, 2, "initial fetch + 1 coalesced follow-up fetch");

    // Also verify dispose settles pending batch cleanly.
    let blockSecond!: () => void;
    let secondStarted!: () => void;
    const secondStartedPromise = new Promise<void>((r) => {
      secondStarted = r;
    });
    sdk.agents!.list = async () => {
      secondStarted();
      await new Promise<void>((r) => {
        blockSecond = r;
      });
      return {
        requestId: "f3_ag_block",
        entries: [],
        pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
      };
    };
    const p1 = directory.refreshAgentsHint();
    await secondStartedPromise;
    const p2 = directory.refreshAgentsHint();
    assert.equal(directory.getPendingRefreshBatchCount(), 1);
    directory.dispose();
    blockSecond();
    await Promise.all([p1, p2]);
    assert.equal(directory.getPendingRefreshBatchCount(), 0);
  });

  it("F4: subscription.release() runs exactly once when subscribe() throws (agents & workspaces)", async () => {
    let wsUnsubCalls = 0;
    let agUnsubCalls = 0;

    const wsSdk: PaseoSDK = {
      workspaces: {
        async list(params) {
          const result: PaseoWorkspaceListResult = {
            requestId: "f4_ws",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
          if (params?.subscribe) {
            result.subscriptionId = "sub_f4_ws";
            result.subscription = {
              subscriptionId: "sub_f4_ws",
              ready: Promise.resolve(result),
              release: async () => {
                wsUnsubCalls += 1;
              },
              subscribe: () => {
                throw new Error("WS_SUBSCRIBE_BOOM");
              },
            };
          }
          return result;
        },
      },
      agents: {
        async list() {
          return {
            requestId: "f4_ws_ag",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
    };
    const wsDir = new PaseoDirectory(
      {
        onSnapshot: () => {},
        onUpsert: () => {},
        onRemove: () => {},
        onEpochReset: () => {},
        onStreamStatus: () => {},
      },
      { reconnectBaseMs: 5000, reconnectMaxMs: 5000 },
    );
    await wsDir.attachIfNeeded(wsSdk);
    wsDir.dispose();
    assert.equal(wsUnsubCalls, 1, "workspace subscription.release must run exactly once on subscribe throw + dispose");

    const agSdk: PaseoSDK = {
      workspaces: {
        async list() {
          return {
            requestId: "f4_ag_ws",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
      agents: {
        async list(params) {
          const result: PaseoAgentListResult = {
            requestId: "f4_ag",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
          if (params?.subscribe) {
            result.subscriptionId = "sub_f4_ag";
            result.subscription = {
              subscriptionId: "sub_f4_ag",
              ready: Promise.resolve(result),
              release: async () => {
                agUnsubCalls += 1;
              },
              subscribe: () => {
                throw new Error("AG_SUBSCRIBE_BOOM");
              },
            };
          }
          return result;
        },
      },
    };
    const agDir = new PaseoDirectory(
      {
        onSnapshot: () => {},
        onUpsert: () => {},
        onRemove: () => {},
        onEpochReset: () => {},
        onStreamStatus: () => {},
      },
      { reconnectBaseMs: 5000, reconnectMaxMs: 5000 },
    );
    await agDir.attachIfNeeded(agSdk);
    agDir.dispose();
    assert.equal(agUnsubCalls, 1, "agent subscription.release must run exactly once on subscribe throw + dispose");
  });
});

describe("sign-off review regressions (G2, G3, G4, G6)", () => {
  it("G2: permission-only idle agent produces identical canonical gen:1 turn_id online vs buildResnapshotEvents()", () => {
    const identity = { instanceId: "paseo_inst_g2", profileKey: "2".repeat(64) };
    const entry = {
      serverId: "srv-g2",
      agentId: "ag-g2",
      workspaceId: "ws-1",
      provider: "claude-code",
      providerSessionId: "ps-g2",
      parentAgentId: null,
      parentServerId: null,
      internal: false,
      archived: false,
      background: false,
      status: "idle",
      activeTurnId: null,
      activeTurnStartedAtMs: null,
      lastSettledTurnId: null,
      pendingPermissionIds: new Set(["perm-1"]),
    };

    const realSessionId = deriveSessionId(identity.profileKey, identity.instanceId, entry.serverId, entry.agentId);
    const expectedTurnId = deriveTurnId(identity.profileKey, realSessionId, "gen:1");

    // (a) Online emission
    const onlineEvents: StageEventPayload[] = [];
    const onlineReducer = new PaseoReducer({
      identity,
      getConnectionId: () => "conn_g2",
      isWorkspaceVisible: () => true,
      isSnapshotLoaded: () => true,
      isStreamLive: () => true,
      onEmit: (ev) => onlineEvents.push(ev),
    });
    onlineReducer.setStreamLive(true);
    onlineReducer.onDirectorySnapshot([entry]);
    assert.equal(onlineEvents.length, 1);
    assert.equal(onlineEvents[0].state, "asking");
    assert.equal(onlineEvents[0].turn_id, expectedTurnId, "online asking turn_id must use canonical gen:1");

    // (b) Initially disconnected, then buildResnapshotEvents() after reconnect
    let conn: string | null = null;
    const offlineReducer = new PaseoReducer({
      identity,
      getConnectionId: () => conn,
      isWorkspaceVisible: () => true,
      isSnapshotLoaded: () => true,
      isStreamLive: () => true,
      onEmit: () => {},
    });
    offlineReducer.setStreamLive(true);
    offlineReducer.onDirectorySnapshot([entry]);
    conn = "conn_g2";
    const recovered = offlineReducer.buildResnapshotEvents();
    assert.equal(recovered.length, 1);
    assert.equal(recovered[0].state, "asking");
    assert.equal(recovered[0].turn_id, expectedTurnId, "resnapshot asking turn_id must match canonical gen:1 (never gen_NaN)");
    assert.equal(recovered[0].turn_id, onlineEvents[0].turn_id);
  });

  it("G3: 5,000 scheduleAgentsRefreshHint() calls while blocked stay at 1 batch with zero extra Promise callbacks", async () => {
    let releaseFirst!: () => void;
    let firstStarted!: () => void;
    const firstStartedPromise = new Promise<void>((r) => {
      firstStarted = r;
    });
    let listCalls = 0;

    const sdk: PaseoSDK = {
      workspaces: {
        async list() {
          return {
            requestId: "g3_ws",
            entries: [],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
      agents: {
        async list() {
          listCalls += 1;
          if (listCalls === 1) {
            firstStarted();
            await new Promise<void>((r) => {
              releaseFirst = r;
            });
          }
          return {
            requestId: `g3_ag_${listCalls}`,
            entries: [{ agent: { id: "ag-g3", serverId: "srv-1", status: "running" } }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
        },
      },
    };

    const directory = new PaseoDirectory({
      onSnapshot: () => {},
      onUpsert: () => {},
      onRemove: () => {},
      onEpochReset: () => {},
      onStreamStatus: () => {},
    });

    const initPromise = directory.attachIfNeeded(sdk);
    await firstStartedPromise;

    for (let i = 0; i < 5_000; i++) {
      directory.scheduleAgentsRefreshHint();
    }
    assert.equal(directory.getPendingRefreshBatchCount(), 1, "5,000 scheduled hints must keep exactly 1 batch");

    releaseFirst();
    await initPromise;
    await waitFor(() => listCalls === 2 && directory.getPendingRefreshBatchCount() === 0, 1500);
    directory.dispose();
  });

  it("OwnedSubscriptions: silent disconnect blocks heartbeats/resnapshot, pagination recovery closes gate, and restore resumes cleanly", async () => {
    interface SimRegistration<T> {
      id: string | null;
      disposed: boolean;
      snapshot: T | undefined;
      observers: Set<PaseoSubscriptionObserver<T>>;
      start(): void;
      disconnected(): void;
      receive(msg: { type: string; payload: unknown }): void;
      release(): Promise<void>;
    }
    function createOwnedPool<T>() {
      let connected = true;
      let generation = 0;
      const regs = new Set<SimRegistration<T>>();
      return {
        get registrationCount() {
          return regs.size;
        },
        observe(request: (onSnap: (snap: T & { subscriptionId: string }) => void) => Promise<void>) {
          let resolveReady!: (v: T) => void;
          let rejectReady!: (err: unknown) => void;
          const ready = new Promise<T>((res, rej) => {
            resolveReady = res;
            rejectReady = rej;
          });
          void ready.catch(() => {});
          let pending: Promise<void> | null = null;
          let teardown: Promise<void> | null = null;
          const reg: SimRegistration<T> = {
            id: null,
            disposed: false,
            snapshot: undefined,
            observers: new Set(),
            start() {
              if (reg.disposed || pending || reg.id || !connected) return;
              const gen = generation;
              pending = request((value) => {
                if (gen !== generation || reg.disposed) return;
                reg.id = value.subscriptionId;
                reg.snapshot = value;
                for (const obs of reg.observers) obs.snapshot(value);
              })
                .then(() => {
                  if (gen === generation && !reg.disposed && reg.snapshot) {
                    resolveReady(reg.snapshot);
                  }
                })
                .catch((err) => {
                  if (gen !== generation) return;
                  rejectReady(err);
                  for (const obs of reg.observers) obs.error?.(err);
                  void handle.release();
                })
                .finally(() => {
                  pending = null;
                  if (gen !== generation && !reg.disposed) reg.start();
                });
            },
            disconnected() {
              reg.id = null;
              reg.snapshot = undefined;
            },
            receive(msg) {
              if (reg.disposed || !reg.id) return;
              for (const obs of reg.observers) obs.update(msg);
            },
            release() {
              if (teardown) return teardown;
              reg.disposed = true;
              reg.id = null;
              reg.observers.clear();
              regs.delete(reg);
              teardown = Promise.resolve();
              return teardown;
            },
          };
          const handle: PaseoOwnedSubscription<T> = {
            get subscriptionId() {
              return reg.id;
            },
            ready,
            subscribe(observer) {
              if (reg.disposed) throw new Error("Subscription released");
              reg.observers.add(observer);
              if (reg.snapshot) observer.snapshot(reg.snapshot);
              return () => {
                reg.observers.delete(observer);
              };
            },
            release: reg.release,
          };
          regs.add(reg);
          reg.start();
          return { handle, reg };
        },
        disconnected() {
          connected = false;
          generation += 1;
          for (const reg of regs) reg.disconnected();
        },
        restore() {
          connected = true;
          for (const reg of regs) reg.start();
        },
        receive(msg: { type: string; payload: unknown }) {
          for (const reg of regs) reg.receive(msg);
        },
      };
    }

    const agPool = createOwnedPool<PaseoAgentListResult>();
    const wsPool = createOwnedPool<PaseoWorkspaceListResult>();
    let agSubSeq = 0;
    let wsSubSeq = 0;
    let agReqSeq = 0;
    let wsReqSeq = 0;
    let holdAgentPage2 = false;
    let releaseAgentPage2: (() => void) | null = null;
    let agentPage2Started!: () => void;
    let agentPage2StartedPromise = new Promise<void>((r) => {
      agentPage2Started = r;
    });
    let currentAgents: PaseoAgentRecord[] = [
      { id: "ag-owned-1", serverId: "srv-1", workspaceId: "ws-1", status: "running", activeTurn: { turnId: "t-owned-1" } },
    ];
    let currentWs: PaseoWorkspaceRecord[] = [{ id: "ws-1", serverId: "srv-1", background: false }];

    const sdk: PaseoSDK = {
      workspaces: {
        async list(params) {
          wsReqSeq += 1;
          const result: PaseoWorkspaceListResult = {
            requestId: `ws_req_${wsReqSeq}`,
            entries: [...currentWs],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
          if (params?.subscribe) {
            const { handle } = wsPool.observe(async (onSnap) => {
              wsSubSeq += 1;
              const snap: PaseoWorkspaceListResult & { subscriptionId: string } = {
                requestId: `ws_req_sub_${wsSubSeq}`,
                subscriptionId: `sub_ws_${wsSubSeq}`,
                entries: [...currentWs],
                pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
              };
              onSnap(snap);
            });
            await handle.ready;
            result.subscriptionId = handle.subscriptionId;
            result.subscription = handle;
          }
          return result;
        },
      },
      agents: {
        async list(params) {
          agReqSeq += 1;
          if (!params?.subscribe && params?.page?.cursor === "p2" && holdAgentPage2) {
            agentPage2Started();
            await new Promise<void>((r) => {
              releaseAgentPage2 = r;
            });
          }
          const plainPage1HasMore = holdAgentPage2 && !params?.subscribe && !params?.page?.cursor;
          const result: PaseoAgentListResult = {
            requestId: `ag_req_${agReqSeq}`,
            entries: currentAgents.map((agent) => ({ agent })),
            pageInfo: {
              nextCursor: plainPage1HasMore ? "p2" : null,
              prevCursor: null,
              hasMore: plainPage1HasMore,
            },
          };
          if (params?.subscribe) {
            const { handle } = agPool.observe(async (onSnap) => {
              agSubSeq += 1;
              const hasMore = holdAgentPage2;
              const snap: PaseoAgentListResult & { subscriptionId: string } = {
                requestId: `ag_req_sub_${agSubSeq}`,
                subscriptionId: `sub_ag_${agSubSeq}`,
                entries: currentAgents.map((agent) => ({ agent })),
                pageInfo: { nextCursor: hasMore ? "p2" : null, prevCursor: null, hasMore },
              };
              onSnap(snap);
            });
            await handle.ready;
            result.subscriptionId = handle.subscriptionId;
            result.subscription = handle;
          }
          return result;
        },
      },
    };

    let clock = 1_797_927_700_000;
    const emitted: StageEventPayload[] = [];
    const statusEvents: boolean[] = [];
    let dir!: PaseoDirectory;
    const reducer = new PaseoReducer({
      identity: { instanceId: "paseo_inst_owned", profileKey: "c".repeat(64) },
      getConnectionId: () => "conn_owned",
      isWorkspaceVisible: (s, w) => dir.isWorkspaceVisible(s, w),
      isSnapshotLoaded: () => dir.isSnapshotLoaded(),
      isStreamLive: () => dir.isStreamConnected(),
      onEmit: (ev) => emitted.push(ev),
      now: () => clock,
    });
    dir = new PaseoDirectory(
      {
        onSnapshot: (agents, meta) => reducer.onDirectorySnapshot(agents, meta),
        onUpsert: (a) => reducer.onDirectoryUpsert(a),
        onRemove: (s, id) => reducer.onDirectoryRemove(s, id),
        onEpochReset: (k) => reducer.onEpochReset(k),
        onStreamStatus: (live) => {
          statusEvents.push(live);
          reducer.setStreamLive(live);
        },
      },
      { reconnectBaseMs: 5, reconnectMaxMs: 15, random: () => 0.5 },
    );

    await dir.attachIfNeeded(sdk);
    assert.equal(dir.isStreamConnected(), true);
    assert.equal(emitted.length, 1);
    assert.equal(emitted[0].seq, 1);
    assert.equal(agPool.registrationCount, 1);
    assert.equal(wsPool.registrationCount, 1);

    // H3: repeated upserts do not emit duplicate stream_connected=true notifications
    const statusCountAfterAttach = statusEvents.length;
    agPool.receive({
      type: "agent_update",
      payload: {
        kind: "upsert",
        agent: {
          id: "ag-owned-1",
          serverId: "srv-1",
          workspaceId: "ws-1",
          status: "running",
          activeTurn: { turnId: "t-owned-1" },
          pendingPermissions: [{ id: "p-1" }],
        },
      },
    });
    agPool.receive({
      type: "agent_update",
      payload: {
        kind: "upsert",
        agent: {
          id: "ag-owned-1",
          serverId: "srv-1",
          workspaceId: "ws-1",
          status: "running",
          activeTurn: { turnId: "t-owned-1" },
          pendingPermissions: [{ id: "p-1" }],
        },
      },
    });
    assert.equal(statusEvents.length, statusCountAfterAttach, "repeated upserts must not duplicate onStreamStatus(true)");
    assert.equal(emitted.length, 2);
    assert.equal(emitted[1].state, "asking");
    assert.equal(emitted[1].seq, 2);

    // Silent disconnect (no observer.error): IDs become null, heartbeats/resnapshot MUST stop immediately!
    wsPool.disconnected();
    assert.equal(dir.isStreamConnected(), false, "workspace-only silent disconnect must close heartbeat gate");
    clock += HEARTBEAT_INTERVAL_MS * 2;
    const beforeWsDisc = emitted.length;
    reducer.emitHeartbeats();
    assert.equal(emitted.length, beforeWsDisc, "no heartbeat when workspace handle id is null");
    assert.equal(reducer.buildResnapshotEvents().length, 0, "no resnapshot when workspace handle id is null");

    agPool.disconnected();
    assert.equal(dir.isStreamConnected(), false);
    clock += HEARTBEAT_INTERVAL_MS * 2;
    reducer.emitHeartbeats();
    assert.equal(emitted.length, beforeWsDisc, "no heartbeat when agent handle id is null");

    // Ordinary restore (new requestId, NO sync reset reason): preserves turn seq and clears permission cleanly
    wsPool.restore();
    agPool.restore();
    await waitFor(() => dir.isStreamConnected() === true, 1000);
    assert.equal(emitted.length, 3);
    assert.equal(emitted[2].state, "working");
    assert.equal(emitted[2].seq, 3, "ordinary restore must keep monotonic seq");
    assert.notEqual(emitted[2].event_id, emitted[0].event_id, "restored working event_id must be unique");

    // Pagination recovery closes heartbeat gate until page 2 completes
    holdAgentPage2 = true;
    agentPage2StartedPromise = new Promise<void>((r) => {
      agentPage2Started = r;
    });
    agPool.disconnected();
    agPool.restore();
    await agentPage2StartedPromise;
    assert.equal(dir.isStreamConnected(), false, "heartbeat gate must remain closed during pagination recovery");
    const countDuringPagination = emitted.length;
    clock += HEARTBEAT_INTERVAL_MS * 2;
    reducer.emitHeartbeats();
    assert.equal(emitted.length, countDuringPagination, "no heartbeat during pagination recovery");
    holdAgentPage2 = false;
    releaseAgentPage2?.();
    await waitFor(() => dir.isStreamConnected() === true, 1000);

    // Heartbeat resumes once connected and reconciled
    clock += HEARTBEAT_INTERVAL_MS * 2;
    reducer.emitHeartbeats();
    assert.equal(emitted.length, countDuringPagination + 1, "heartbeat must resume after recovery");
    assert.equal(emitted.at(-1)!.seq, 4);

    // Terminal completion on the same turn still accepted with monotonic seq
    reducer.onTurnAfter({
      agent: { id: "ag-owned-1", serverId: "srv-1", workspaceId: "ws-1", parentAgentId: null, provider: "claude", background: false },
      turnId: "t-owned-1",
      outcome: { kind: "completed" },
    });
    assert.equal(emitted.at(-1)!.state, "done");
    assert.equal(emitted.at(-1)!.seq, 5);
    assert.equal(new Set(emitted.map((e) => e.event_id)).size, emitted.length, "all event_ids must be unique");

    dir.dispose();
    assert.equal(agPool.registrationCount, 0);
    assert.equal(wsPool.registrationCount, 0);
  });

  it("OwnedSubscriptions: agents & workspaces recovery errors rebuild once per domain and dispose never resurrects", async () => {
    interface SimReg<T> {
      id: string | null;
      disposed: boolean;
      snapshot: T | undefined;
      observers: Set<PaseoSubscriptionObserver<T>>;
      start(): void;
      disconnected(): void;
      receive(msg: { type: string; payload: unknown }): void;
      release(): Promise<void>;
    }
    function createPool<T>() {
      let connected = true;
      let generation = 0;
      const regs = new Set<SimReg<T>>();
      return {
        get registrationCount() {
          return regs.size;
        },
        observe(request: (onSnap: (snap: T & { subscriptionId: string }) => void) => Promise<void>) {
          let resolveReady!: (v: T) => void;
          let rejectReady!: (err: unknown) => void;
          const ready = new Promise<T>((res, rej) => {
            resolveReady = res;
            rejectReady = rej;
          });
          void ready.catch(() => {});
          let pending: Promise<void> | null = null;
          let teardown: Promise<void> | null = null;
          const reg: SimReg<T> = {
            id: null,
            disposed: false,
            snapshot: undefined,
            observers: new Set(),
            start() {
              if (reg.disposed || pending || reg.id || !connected) return;
              const gen = generation;
              pending = request((value) => {
                if (gen !== generation || reg.disposed) return;
                reg.id = value.subscriptionId;
                reg.snapshot = value;
                for (const obs of reg.observers) obs.snapshot(value);
              })
                .then(() => {
                  if (gen === generation && !reg.disposed && reg.snapshot) resolveReady(reg.snapshot);
                })
                .catch((err) => {
                  if (gen !== generation) return;
                  rejectReady(err);
                  for (const obs of reg.observers) obs.error?.(err);
                  void handle.release();
                })
                .finally(() => {
                  pending = null;
                  if (gen !== generation && !reg.disposed) reg.start();
                });
            },
            disconnected() {
              reg.id = null;
              reg.snapshot = undefined;
            },
            receive(msg) {
              if (reg.disposed || !reg.id) return;
              for (const obs of reg.observers) obs.update(msg);
            },
            release() {
              if (teardown) return teardown;
              reg.disposed = true;
              reg.id = null;
              reg.observers.clear();
              regs.delete(reg);
              teardown = Promise.resolve();
              return teardown;
            },
          };
          const handle: PaseoOwnedSubscription<T> = {
            get subscriptionId() {
              return reg.id;
            },
            ready,
            subscribe(observer) {
              if (reg.disposed) throw new Error("Subscription released");
              reg.observers.add(observer);
              if (reg.snapshot) observer.snapshot(reg.snapshot);
              return () => {
                reg.observers.delete(observer);
              };
            },
            release: reg.release,
          };
          regs.add(reg);
          reg.start();
          return handle;
        },
        disconnected() {
          connected = false;
          generation += 1;
          for (const reg of regs) reg.disconnected();
        },
        restore() {
          connected = true;
          for (const reg of regs) reg.start();
        },
        receive(msg: { type: string; payload: unknown }) {
          for (const reg of regs) reg.receive(msg);
        },
      };
    }

    const agPool = createPool<PaseoAgentListResult>();
    const wsPool = createPool<PaseoWorkspaceListResult>();
    let agSubAttempt = 0;
    let wsSubAttempt = 0;
    let failNextAgRestore = false;
    let failNextWsRestore = false;
    const upserts: string[] = [];
    const emitted: StageEventPayload[] = [];

    const sdk: PaseoSDK = {
      workspaces: {
        async list(params) {
          const result: PaseoWorkspaceListResult = {
            requestId: `w_r_${wsSubAttempt}`,
            entries: [{ id: "ws-vis", serverId: "srv-1", background: false }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
          if (params?.subscribe) {
            const handle = wsPool.observe(async (onSnap) => {
              wsSubAttempt += 1;
              if (failNextWsRestore) {
                failNextWsRestore = false;
                throw new Error("ws_restore_failed");
              }
              onSnap({
                requestId: `w_s_${wsSubAttempt}`,
                subscriptionId: `sub_w_${wsSubAttempt}`,
                entries: [{ id: "ws-vis", serverId: "srv-1", background: false }],
                pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
              });
            });
            await handle.ready;
            result.subscriptionId = handle.subscriptionId;
            result.subscription = handle;
          }
          return result;
        },
      },
      agents: {
        async list(params) {
          const result: PaseoAgentListResult = {
            requestId: `a_r_${agSubAttempt}`,
            entries: [{ agent: { id: "ag-rec-1", serverId: "srv-1", workspaceId: "ws-vis", status: "running", activeTurn: { turnId: "tr-1" } } }],
            pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
          };
          if (params?.subscribe) {
            const handle = agPool.observe(async (onSnap) => {
              agSubAttempt += 1;
              if (failNextAgRestore) {
                failNextAgRestore = false;
                throw new Error("ag_restore_failed");
              }
              onSnap({
                requestId: `a_s_${agSubAttempt}`,
                subscriptionId: `sub_a_${agSubAttempt}`,
                entries: [{ agent: { id: "ag-rec-1", serverId: "srv-1", workspaceId: "ws-vis", status: "running", activeTurn: { turnId: "tr-1" } } }],
                pageInfo: { nextCursor: null, prevCursor: null, hasMore: false },
              });
            });
            await handle.ready;
            result.subscriptionId = handle.subscriptionId;
            result.subscription = handle;
          }
          return result;
        },
      },
    };

    let dir!: PaseoDirectory;
    const reducer = new PaseoReducer({
      identity: { instanceId: "paseo_inst_rec", profileKey: "d".repeat(64) },
      getConnectionId: () => "conn_rec",
      isWorkspaceVisible: (s, w) => dir.isWorkspaceVisible(s, w),
      isSnapshotLoaded: () => dir.isSnapshotLoaded(),
      isStreamLive: () => dir.isStreamConnected(),
      onEmit: (ev) => emitted.push(ev),
    });
    dir = new PaseoDirectory(
      {
        onSnapshot: (agents, meta) => reducer.onDirectorySnapshot(agents, meta),
        onUpsert: (a) => {
          upserts.push(a.agentId);
          reducer.onDirectoryUpsert(a);
        },
        onRemove: (s, id) => reducer.onDirectoryRemove(s, id),
        onEpochReset: (k) => reducer.onEpochReset(k),
        onStreamStatus: (live) => reducer.setStreamLive(live),
      },
      { reconnectBaseMs: 5, reconnectMaxMs: 15, random: () => 0.5 },
    );

    await dir.attachIfNeeded(sdk);
    assert.equal(agPool.registrationCount, 1);
    assert.equal(wsPool.registrationCount, 1);
    assert.equal(agSubAttempt, 1);
    assert.equal(wsSubAttempt, 1);
    assert.equal(dir.isStreamConnected(), true);

    // 1. Agents restore fails -> OwnedSubscriptions releases agent handle -> controlled rebuild re-subscribes ONLY agents
    failNextAgRestore = true;
    agPool.disconnected();
    agPool.restore();
    await waitFor(() => agPool.registrationCount === 1 && dir.isStreamConnected() === true && agSubAttempt >= 3, 1500);
    assert.equal(wsPool.registrationCount, 1, "workspace must keep exactly 1 registration");
    assert.equal(wsSubAttempt, 1, "healthy workspace subscription must not be unnecessarily re-subscribed");

    // Verify rebuilt agent subscription receives live updates
    agPool.receive({
      type: "agent_update",
      payload: {
        kind: "upsert",
        agent: { id: "ag-rec-2", serverId: "srv-1", workspaceId: "ws-vis", status: "running", activeTurn: { turnId: "tr-2" } },
      },
    });
    assert.equal(upserts.includes("ag-rec-2"), true);

    // 2. Workspaces restore fails -> OwnedSubscriptions releases workspace handle -> controlled rebuild re-subscribes ONLY workspaces
    const agAttemptsBeforeWsFail = agSubAttempt;
    failNextWsRestore = true;
    wsPool.disconnected();
    wsPool.restore();
    await waitFor(() => wsPool.registrationCount === 1 && dir.isStreamConnected() === true && wsSubAttempt >= 3, 1500);
    assert.equal(agPool.registrationCount, 1, "agent must keep exactly 1 registration");
    assert.equal(agSubAttempt, agAttemptsBeforeWsFail, "healthy agent subscription must not be unnecessarily re-subscribed");

    // Verify rebuilt workspace subscription propagates background visibility change
    wsPool.receive({
      type: "workspace_update",
      payload: {
        kind: "upsert",
        workspace: { id: "ws-vis", serverId: "srv-1", background: true },
      },
    });
    assert.equal(dir.isWorkspaceVisible("srv-1", "ws-vis"), false);
    assert.equal(emitted.some((e) => e.state === "idle"), true);

    // 3. Failure followed by dispose() before backoff fires must NEVER resurrect subscriptions
    failNextAgRestore = true;
    agPool.disconnected();
    agPool.restore();
    const agAttemptsBeforeDispose = agSubAttempt;
    const wsAttemptsBeforeDispose = wsSubAttempt;
    dir.dispose();
    await new Promise((r) => setTimeout(r, 60));
    assert.equal(agPool.registrationCount, 0);
    assert.equal(wsPool.registrationCount, 0);
    assert.equal(agSubAttempt, agAttemptsBeforeDispose, "dispose must prevent agent resubscribe");
    assert.equal(wsSubAttempt, wsAttemptsBeforeDispose, "dispose must prevent workspace resubscribe");
  });

  it("Risk 1: StageClient sanitizes untrusted diagnostic fields and handles null/invalid overlap_diagnostics without throwing", async () => {
    const env = makeTempEnv();
    const stage = await startMockStage(env.token);
    const logs: string[] = [];
    const secretTokens = [
      "SECRET_GEN_1",
      "SECRET_PROV_2",
      "SECRET_ACT_3",
      "SECRET_REASON_4",
      "SECRET_ERR_5",
      "SECRET_EV_REASON_6",
      "SECRET_CLEARED_7",
      "SECRET_RAW_ITEM_8",
    ];
    let renewStep = 0;

    stage.setHandler((req, res) => {
      if (req.url === "/adapters/renew") {
        renewStep += 1;
        if (renewStep === 1) {
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({
            ok: true,
            connection_id: "conn_1",
            generation: "SECRET_GEN_1",
            lease_duration_ms: 30_000,
            reconciled_dropped: -5,
            overlap_diagnostics: [
              null,
              "SECRET_RAW_ITEM_8",
              { provider: "SECRET_PROV_2", action: "SECRET_ACT_3", reason: "SECRET_REASON_4" },
              { provider: "claude-code", action: "suppress_paseo_unverified_overlap", reason: "standalone_hook_installed_and_provider_unverified" },
            ],
          }));
          return true;
        }
        res.writeHead(409, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: false, error: "SECRET_ERR_5" }));
        return true;
      }
      if (req.url === "/event") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: true, accepted: false, reason: "SECRET_EV_REASON_6" }));
        return true;
      }
      if (req.url === "/adapters/release") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: true, revoked: true, cleared_sessions: "SECRET_CLEARED_7" }));
        return true;
      }
      return false;
    });

    try {
      const identity = loadOrCreateProfileIdentity(env.dataDir);
      const client = new StageClient({
        port: stage.port,
        tokenPath: env.tokenPath,
        identity,
        writerNonce: generateWriterNonce(),
        renewIntervalMs: 60_000,
        getActiveSessionIds: () => [],
        getClaims: () => [],
        getResnapshotEvents: () => [],
        onDiagnostic: (msg) => logs.push(msg),
      });

      assert.equal(await client.start(), true);
      assert.equal(await client.renewOnce(), true);

      client.enqueue({
        v: 2,
        type: "agent.status",
        source: "paseo",
        harness: "paseo",
        connection_id: client.getConnectionId()!,
        session_id: deriveSessionId(identity.profileKey, identity.instanceId, "srv-1", "ag-diag"),
        turn_id: deriveTurnId(identity.profileKey, "s", "t"),
        seq: 1,
        event_id: deriveEventId(identity.profileKey, "s", "t", "working", 1),
        occurred_at_ms: Date.now(),
        state: "working",
      });
      await client.flush();
      assert.equal(await client.renewOnce(), false);
      await client.shutdown();

      const combined = logs.join("\n");
      for (const secret of secretTokens) {
        assert.equal(combined.includes(secret), false, `diagnostic leaked untrusted token: ${secret}`);
      }
      assert.match(combined, /renew ok=true generation=unknown dropped=unknown overlap_count=4 overlap_invalid=2 overlap=unknown:unknown,claude-code:suppress_paseo_unverified_overlap/);
      assert.match(combined, /event state=working accepted=false reason=unknown/);
      assert.match(combined, /renew conflict=unknown/);
      assert.match(combined, /release ok=true cleared=unknown/);
    } finally {
      await stage.close();
      env.cleanup();
    }
  });
});
