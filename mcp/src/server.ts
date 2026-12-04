// Builds the MCP server from the tool table. Stateless: every call is one HTTP request to the router.
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import type { CallToolResult } from "@modelcontextprotocol/sdk/types.js";
import { NetsimClient, NetsimError } from "./client.js";
import { TOOLS, buildRequest, type ToolDef } from "./tools.js";

export const VERSION = "0.1.0";

const INSTRUCTIONS =
  "netsim makes the internet bad on purpose for devices on a test router's LAN. Typical flow: get_status, " +
  "list_devices to find the device under test, apply an impairment with a deliberate duration_s, test the app, " +
  "get_event_log to line up timings, then reset_network. Every impairment reverts by itself after duration_s; " +
  "never send hold: true unless the user asked for an indefinite impairment. The router's own API is never impaired.";

function text(s: string) {
  return { type: "text" as const, text: s };
}

export async function callTool(client: NetsimClient, t: ToolDef, args: Record<string, unknown>): Promise<CallToolResult> {
  try {
    const req = buildRequest(t, args);
    const data = (await client.request(req.method, req.path, {
      query: req.query,
      body: req.method === "GET" || req.method === "DELETE" ? undefined : req.body,
      pending: t.pending,
      tool: t.name,
    })) as Record<string, any>;
    const shown = t.shape ? t.shape(data, args) : data;
    let summary: string;
    try {
      summary = t.summarize(data, args);
    } catch {
      summary = `${t.name} done.`;
    }
    return { content: [text(summary), text(JSON.stringify(shown))] };
  } catch (err) {
    if (err instanceof NetsimError) {
      const content = [text(err.message)];
      if (err.body !== undefined) content.push(text(JSON.stringify(err.body)));
      return { isError: true, content };
    }
    return { isError: true, content: [text(`netsim-mcp internal error in ${t.name}: ${(err as Error)?.message ?? err}`)] };
  }
}

export function createServer(client: NetsimClient): McpServer {
  const server = new McpServer({ name: "netsim-mcp", version: VERSION }, { instructions: INSTRUCTIONS });
  for (const t of TOOLS) {
    server.registerTool(
      t.name,
      {
        title: t.title,
        description: t.description,
        inputSchema: t.input,
        annotations: {
          title: t.title,
          readOnlyHint: !!t.readOnly,
          destructiveHint: !!t.impairing,
          idempotentHint: t.readOnly || t.name === "reset_network",
          openWorldHint: false,
        },
      },
      async (args: Record<string, unknown>) => callTool(client, t, args ?? {}),
    );
  }
  return server;
}
