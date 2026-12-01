import { readMcpServer } from '@rasm/dva/preferences.node';
import { NetAddress } from 'effect/net';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MCP_SERVER = { preferences: { root: ['Documents', 'Adobe'], folder: 'Premiere Pro', file: 'Profile-*/Adobe Premiere Pro* Prefs' }, server: NetAddress.ipv4Loopback, ports: [3000], path: 'premiere/mcp', authenticated: true } as const;
const mcpServer: { readonly path: string; readonly read: ReturnType<typeof readMcpServer> } = { path: MCP_SERVER.path, read: readMcpServer(MCP_SERVER) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { mcpServer };
