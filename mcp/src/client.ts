// HTTP layer: one request per call, no retries, short timeout, router errors passed through.
// The token is only ever put in the Authorization header. It never appears in a message.

export const DEFAULT_TIMEOUT_MS = 8000;

export interface Config {
  baseUrl: string | null; // normalised, ends in /api/v1
  token: string | null;
  timeoutMs: number;
}

/** Accepts `http://192.168.1.1:8080`, `.../api/v1`, a trailing slash, or no scheme. */
export function normaliseUrl(raw: string | undefined): string | null {
  let u = (raw ?? "").trim();
  if (!u) return null;
  if (!/^[a-z][a-z0-9+.-]*:\/\//i.test(u)) u = "http://" + u;
  u = u.replace(/\/+$/, "");
  if (!/\/api\/v1$/.test(u)) u += "/api/v1";
  return u;
}

export function configFromEnv(env: NodeJS.ProcessEnv = process.env): Config {
  const t = Number(env.NETSIM_TIMEOUT_MS);
  return {
    baseUrl: normaliseUrl(env.NETSIM_URL),
    token: (env.NETSIM_TOKEN ?? "").trim() || null,
    timeoutMs: Number.isFinite(t) && t > 0 ? t : DEFAULT_TIMEOUT_MS,
  };
}

export interface RouterError {
  code?: string;
  message?: string;
  field?: string | null;
}

/** An error to show to the caller as-is. `body` is the router's parsed JSON, when there was one. */
export class NetsimError extends Error {
  constructor(
    message: string,
    public readonly kind: "config" | "unreachable" | "timeout" | "unauthorized" | "not_available" | "router",
    public readonly status?: number,
    public readonly body?: unknown,
  ) {
    super(message);
    this.name = "NetsimError";
  }
}

export interface RequestOptions {
  query?: Record<string, string | undefined>;
  body?: Record<string, unknown>;
  /** The endpoint arrives in a later router phase: a 404 then means "not there yet", not "no such thing". */
  pending?: boolean;
  /** Tool name, for messages. */
  tool?: string;
}

function routerError(body: unknown): RouterError | null {
  if (body && typeof body === "object" && "error" in body) {
    const e = (body as { error: unknown }).error;
    if (e && typeof e === "object") return e as RouterError;
  }
  return null;
}

function describeRouterError(e: RouterError | null): string {
  if (!e) return "";
  let s = `${e.code ?? "error"}: ${e.message ?? "(no message)"}`;
  if (e.field) s += ` (field: ${e.field})`;
  return s;
}

export class NetsimClient {
  constructor(private readonly cfg: Config) {}

  get baseUrl(): string | null {
    return this.cfg.baseUrl;
  }

  async request(method: string, path: string, opts: RequestOptions = {}): Promise<unknown> {
    const { baseUrl, token, timeoutMs } = this.cfg;
    if (!baseUrl)
      throw new NetsimError(
        "NETSIM_URL is not set. Set it to the router's LAN address, for example http://192.168.1.1:8080, in the MCP server's environment.",
        "config",
      );
    if (!token)
      throw new NetsimError(
        "NETSIM_TOKEN is not set. Read the token on the router with `uci get netsim.main.token` and put it in the MCP server's environment.",
        "config",
      );

    let url = baseUrl + path;
    const q = Object.entries(opts.query ?? {}).filter(([, v]) => v !== undefined && v !== "");
    if (q.length) url += "?" + q.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v as string)}`).join("&");

    const headers: Record<string, string> = {
      Authorization: `Bearer ${token}`,
      "X-Netsim-Source": "mcp",
      Accept: "application/json",
    };
    let payload: string | undefined;
    if (opts.body && Object.keys(opts.body).length) {
      payload = JSON.stringify(opts.body);
      headers["Content-Type"] = "application/json";
    }

    let res: Response;
    try {
      res = await fetch(url, { method, headers, body: payload, signal: AbortSignal.timeout(timeoutMs) });
    } catch (err) {
      const e = err as { name?: string; cause?: { code?: string; message?: string }; message?: string };
      if (e?.name === "TimeoutError" || e?.name === "AbortError")
        throw new NetsimError(
          `The netsim router at ${baseUrl} did not answer within ${Math.round(timeoutMs / 100) / 10} s. ` +
            "The change may or may not have been applied: call get_status once the router answers. " +
            "Check that this machine is on the simulator's LAN and that NETSIM_URL is right.",
          "timeout",
        );
      const why = e?.cause?.code ?? e?.cause?.message ?? e?.message ?? "connection failed";
      throw new NetsimError(
        `Could not reach the netsim router at ${baseUrl} (${why}). Check that this machine is on the simulator's LAN ` +
          "(connected to the netsim router's Wi-Fi or Ethernet) and that NETSIM_URL is right. Nothing was changed.",
        "unreachable",
      );
    }

    let text: string;
    try {
      text = await res.text();
    } catch (err) {
      const e = err as { name?: string };
      throw new NetsimError(
        `The connection to the netsim router at ${baseUrl} broke while reading its answer to ${opts.tool ?? method + " " + path}` +
          `${e?.name === "TimeoutError" ? " (timed out)" : ""}. The change may or may not have been applied: call get_status.`,
        "unreachable",
        res.status,
      );
    }
    let data: unknown = undefined;
    let isJson = false;
    if (text.trim()) {
      try {
        data = JSON.parse(text);
        isJson = true;
      } catch {
        data = text;
      }
    }

    if (res.ok) {
      if (!text.trim())
        throw new NetsimError(
          `The router answered ${method} ${path} with ${res.status} and an empty body. Call get_status to see the state.`,
          "router",
          res.status,
        );
      if (!isJson)
        throw new NetsimError(
          `The router answered ${method} ${path} with ${res.status} but the body is not JSON: ${text.slice(0, 200)}`,
          "router",
          res.status,
        );
      return data;
    }

    const re = routerError(data);
    const detail = describeRouterError(re) || (typeof data === "string" ? data.slice(0, 200) : `HTTP ${res.status}`);
    const what = opts.tool ?? `${method} ${path}`;

    if (res.status === 401)
      throw new NetsimError(
        "The router rejected the token (401 unauthorized): NETSIM_TOKEN is wrong or missing. " +
          "Read the right one on the router with `uci get netsim.main.token`.",
        "unauthorized",
        401,
        isJson ? data : undefined,
      );
    if (res.status === 501 || (opts.pending && res.status === 405))
      throw new NetsimError(
        `${what} is not available on this router yet (the router answered ${res.status}, ${detail}). ` +
          "This netsim version does not implement it; nothing was changed.",
        "not_available",
        res.status,
        isJson ? data : undefined,
      );
    // 404 on a not-yet-built endpoint can also mean "no such scenario/reservation": keep the router's words.
    if (opts.pending && res.status === 404)
      throw new NetsimError(
        `${what}: the router answered 404 (${detail}). Unless that names a missing item, ${what} is not available ` +
          "on this router yet. Nothing was changed.",
        "not_available",
        res.status,
        isJson ? data : undefined,
      );
    if (res.status === 409 && re?.code === "would_cut_requester")
      throw new NetsimError(
        `The router refused ${what}: ${res.status} ${detail}. Nothing was changed: netsim never cuts the connection of ` +
          "the device that sends the request (safety rule S1). Send it from another device, e.g. one on a LAN cable.",
        "router",
        res.status,
        isJson ? data : undefined,
      );
    throw new NetsimError(`The router refused ${what}: ${res.status} ${detail}`, "router", res.status, isJson ? data : undefined);
  }
}
