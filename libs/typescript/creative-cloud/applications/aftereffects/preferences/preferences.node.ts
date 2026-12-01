import { readMcpServer } from '@rasm/dva/preferences.node';
import { NetAddress } from 'effect/net';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MCP_SERVER = { preferences: { root: ['Library', 'Preferences', 'Adobe'], folder: 'After Effects', file: 'Adobe After Effects * MC Prefs' }, server: NetAddress.ipv4Loopback, ports: [3100, 3000], path: 'aftereffects/mcp', authenticated: false } as const;
const mcpServer: { readonly path: string; readonly read: ReturnType<typeof readMcpServer> } = { path: MCP_SERVER.path, read: readMcpServer(MCP_SERVER) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { mcpServer };
