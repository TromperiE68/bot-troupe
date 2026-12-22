import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { PaseoDirectory } from "./server/directory.ts";
import { generateWriterNonce, loadOrCreateProfileIdentity } from "./server/encoding.ts";
import { HEARTBEAT_INTERVAL_MS, PaseoReducer } from "./server/reducer.ts";
import { StageClient } from "./server/stageClient.ts";
import type {
  PaseoPluginSettings,
  PaseoSDK,
  PaseoServerContext,
  PaseoUnsubscribe,
  PluginCleanup,
  ResolvedBridgeConfig,
} from "./server/types.ts";

export const DEFAULT_STAGE_PORT = 19882;
export const DEFAULT_TOKEN_PATH = join(homedir(), ".local", "share", "orca-pet-stage", "auth.token");
export const DEFAULT_DATA_DIR = join(homedir(), ".local", "share", "bot-troupe-stage-bridge");

export function expandTilde(rawPath: string): string {
  if (rawPath === "~") return homedir();
  if (rawPath.startsWith("~/")) return join(homedir(), rawPath.slice(2));
  return rawPath;
}

export function resolveConfig(
  settings?: PaseoPluginSettings,
  env: NodeJS.ProcessEnv = process.env,
  explicitDataDir?: string,
): ResolvedBridgeConfig {
  let port = DEFAULT_STAGE_PORT;
  if (typeof settings?.port === "number" && Number.isInteger(settings.port) && settings.port >= 1 && settings.port <= 65535) {
    port = settings.port;
  } else if (typeof env.ORCA_PET_STAGE_PORT === "string" && env.ORCA_PET_STAGE_PORT.trim().length > 0) {
    const parsed = Number(env.ORCA_PET_STAGE_PORT.trim());
    if (Number.isInteger(parsed) && parsed >= 1 && parsed <= 65535) {
      port = parsed;
    }
  }

  let tokenPath = DEFAULT_TOKEN_PATH;
  if (typeof settings?.tokenPath === "string" && settings.tokenPath.trim().length > 0) {
    tokenPath = resolve(expandTilde(settings.tokenPath.trim()));
  } else if (typeof env.ORCA_PET_STAGE_TOKEN_PATH === "string" && env.ORCA_PET_STAGE_TOKEN_PATH.trim().length > 0) {
    tokenPath = resolve(expandTilde(env.ORCA_PET_STAGE_TOKEN_PATH.trim()));
  }

  const dataDir = typeof explicitDataDir === "string" && explicitDataDir.trim().length > 0
    ? resolve(expandTilde(explicitDataDir.trim()))
    : DEFAULT_DATA_DIR;

  return { port, tokenPath, dataDir };
}

export interface BridgeOptions {
  settings?: PaseoPluginSettings;
  dataDir?: string;
  now?: () => number;
  renewIntervalMs?: number;
  heartbeatIntervalMs?: number;
  onDiagnostic?: (message: string) => void;
}

export interface BridgeHandle {
  dispose(): Promise<void>;
  getStats(): ReturnType<StageClient["getStats"]>;
  isInitialized(): boolean;
  flush(): Promise<void>;
  renewOnce(): Promise<boolean>;
  triggerHeartbeat(): void;
}

/**
 * Create the bridge controller and attach ONLY non-blocking notification hooks via
 * Paseo's `server.addHook(...)` API:
 *   - agent.create.after
 *   - agent.turn.before
 *   - agent.turn.after
 *   - agent.permission.after
 *   - agent.close.after
 *   - agent.archive.after
 *
 * NEVER registers: agent.permission.before, agent.message.before, or agent.open.before.
 */
export function createBridge(
  server: PaseoServerContext,
  options?: BridgeOptions,
): BridgeHandle {
  const config = resolveConfig(options?.settings, process.env, options?.dataDir);
  const identity = loadOrCreateProfileIdentity(config.dataDir);
  const writerNonce = generateWriterNonce();
  const heartbeatIntervalMs = options?.heartbeatIntervalMs ?? HEARTBEAT_INTERVAL_MS;
  const log = options?.onDiagnostic ?? ((msg: string) => {
    const safeMsg = msg.replace(/[\u0000-\u001f\u007f]/g, " ");
    console.info(`[bot-troupe-stage-bridge] ${safeMsg}`);
  });

  let disposed = false;
  let started = false;
  let clientInitSettled = false;
  let heartbeatTimer: ReturnType<typeof setInterval> | null = null;
  const hookCleanups: PaseoUnsubscribe[] = [];
  let directory!: PaseoDirectory;
  let reducer!: PaseoReducer;

  const client = new StageClient({
    port: config.port,
    tokenPath: config.tokenPath,
    identity,
    writerNonce,
    renewIntervalMs: options?.renewIntervalMs,
    getActiveSessionIds: () => reducer.getActiveSessionIds(),
    getClaims: (matchingKey) => reducer.getClaims(matchingKey),
    getResnapshotEvents: () => (disposed ? [] : reducer.buildResnapshotEvents()),
    onDiagnostic: log,
  });

  reducer = new PaseoReducer({
    identity,
    getConnectionId: () => client.getConnectionId(),
    isWorkspaceVisible: (serverId, workspaceId) => directory.isWorkspaceVisible(serverId, workspaceId),
    isSnapshotLoaded: () => directory.isSnapshotLoaded(),
    isStreamLive: () => directory.isStreamConnected(),
    onEmit: (event) => {
      if (!disposed) {
        client.enqueue(event);
      }
    },
    now: options?.now,
  });

  directory = new PaseoDirectory({
    onSnapshot: (agents, meta) => {
      log(`directory snapshot count=${agents.length}${meta.epochReset ? ` reset=${meta.epochReset}` : ""}`);
      reducer.onDirectorySnapshot(agents, meta);
    },
    onUpsert: (agent) => {
      reducer.onDirectoryUpsert(agent);
    },
    onRemove: (serverId, agentId) => {
      reducer.onDirectoryRemove(serverId, agentId);
    },
    onEpochReset: (kind) => {
      log(`directory epoch_reset=${kind}`);
      reducer.onEpochReset(kind);
    },
    onStreamStatus: (connected) => {
      log(`directory stream_connected=${connected}`);
      reducer.setStreamLive(connected);
    },
  });

  const ensureStarted = (sdk: PaseoSDK | undefined, source: "eager" | "lazy"): void => {
    if (disposed || !sdk) return;
    if (!started) {
      started = true;
      log(`initializing activation=${source} port=${config.port}`);
      heartbeatTimer = setInterval(() => {
        if (!disposed) {
          reducer.emitHeartbeats();
        }
      }, heartbeatIntervalMs);
      if (typeof heartbeatTimer.unref === "function") {
        heartbeatTimer.unref();
      }
      void client.start().catch(() => {
        // Safe: StageClient manages bounded retry and never logs raw error text.
      }).then(() => {
        clientInitSettled = true;
        if (!disposed) {
          void directory.attachIfNeeded(sdk).catch(() => {
            // Safe: PaseoDirectory manages bounded jittered reconnect.
          });
        }
      });
    } else if (clientInitSettled && !directory.isAttached()) {
      void directory.attachIfNeeded(sdk).catch(() => {
        // Safe: PaseoDirectory manages bounded jittered reconnect.
      });
    }
  };

  // Register ONLY notification hooks synchronously via real Paseo 0.22.2/0.22.3 addHook API.
  const registerHook = (unsub: PaseoUnsubscribe | void): void => {
    if (typeof unsub === "function") {
      hookCleanups.push(unsub);
    }
  };

  registerHook(server.addHook("agent.create.after", (event, context) => {
    ensureStarted(context.paseo ?? server.paseo, context.paseo ? "lazy" : "eager");
    reducer.onCreateAfter(event);
  }));

  registerHook(server.addHook("agent.turn.before", (event, context) => {
    ensureStarted(context.paseo ?? server.paseo, context.paseo ? "lazy" : "eager");
    reducer.onTurnBefore(event);
  }));

  registerHook(server.addHook("agent.turn.after", (event, context) => {
    ensureStarted(context.paseo ?? server.paseo, context.paseo ? "lazy" : "eager");
    reducer.onTurnAfter(event);
  }));

  registerHook(server.addHook("agent.permission.after", (event, context) => {
    ensureStarted(context.paseo ?? server.paseo, context.paseo ? "lazy" : "eager");
    reducer.onPermissionAfter(event);
    directory.scheduleAgentsRefreshHint();
  }));

  registerHook(server.addHook("agent.close.after", (event, context) => {
    ensureStarted(context.paseo ?? server.paseo, context.paseo ? "lazy" : "eager");
    reducer.onCloseAfter(event);
  }));

  registerHook(server.addHook("agent.archive.after", (event, context) => {
    ensureStarted(context.paseo ?? server.paseo, context.paseo ? "lazy" : "eager");
    reducer.onArchiveAfter(event);
  }));

  log("hooks registered (6 notification hooks)");

  // Paseo M (main): start directory & workspace subscription immediately at activation.
  // Paseo R (v0.22.2/0.22.3): `server.paseo` is absent; wait lazily for first hook's `context.paseo`.
  if (server.paseo) {
    ensureStarted(server.paseo, "eager");
  }

  const dispose = async (): Promise<void> => {
    if (disposed) return;
    disposed = true;
    while (hookCleanups.length > 0) {
      const cleanup = hookCleanups.pop();
      if (typeof cleanup === "function") {
        try {
          cleanup();
        } catch {
          // Best-effort hook cleanup.
        }
      }
    }
    if (heartbeatTimer !== null) {
      clearInterval(heartbeatTimer);
      heartbeatTimer = null;
    }
    directory.dispose();
    await client.shutdown();
    log("disposed");
  };

  return {
    dispose,
    getStats: () => client.getStats(),
    isInitialized: () => started,
    flush: () => client.flush(),
    renewOnce: () => client.renewOnce(),
    triggerHeartbeat: () => reducer.emitHeartbeats(),
  };
}

/**
 * Real Paseo 0.22.2/0.22.3 server plugin entrypoint.
 * Must default-export a function returning a cleanup function.
 */
export default function contribute(server: PaseoServerContext): PluginCleanup {
  const bridge = createBridge(server);
  return () => bridge.dispose();
}
