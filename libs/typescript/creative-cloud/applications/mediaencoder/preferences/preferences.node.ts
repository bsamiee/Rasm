import { readMcpServer } from '@rasm/dva/preferences.node';
import { NetAddress } from 'effect/net';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MCP_SERVER = { preferences: { root: ['Documents', 'Adobe'], folder: 'Adobe Media Encoder', file: 'Adobe Media Encoder Prefs' }, server: NetAddress.ipv6Loopback, ports: [3001], path: 'ame/mcp', authenticated: false } as const;
const mcpServer: { readonly path: string; readonly read: ReturnType<typeof readMcpServer> } = { path: MCP_SERVER.path, read: readMcpServer(MCP_SERVER) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { mcpServer };
