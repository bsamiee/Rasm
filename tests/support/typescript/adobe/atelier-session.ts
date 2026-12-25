import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layerUndici } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { ServerConfig } from '@rasm/mcp/server-config';
import { SearchError } from '@rasm/search/errors';
import { Context, Effect, Layer, Record, Schema, Struct } from 'effect';
import { McpClient, McpProtocol } from 'effect/ai';
import { searchForWorkspaceRoot } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

const Opened = Schema.Struct({ handle: Schema.NonEmptyString });
const Reply = Schema.Struct({ result: Schema.optionalKey(Schema.Json) });

class AtelierSession extends Context.Service<AtelierSession>()('@rasm/testing-adobe/atelier-session/AtelierSession', {
    make: Effect.fnUntraced(function* (application: string) {
        const config = pathToFileURL(join(searchForWorkspaceRoot(import.meta.dirname), 'plugins', 'shared', 'adobe', '.mcp.json'));
        const url = yield* ServerConfig.serverUrl(config, 'atelier').pipe(Effect.provide(layer), Effect.orDie);
        const client = yield* McpClient.layerHttp({ name: '@rasm/testing-adobe', version: '0.1.0', url: url.href, protocol: McpProtocol.v2026_07_28 }).pipe(Layer.provide(layerUndici), Layer.build, Effect.map(Context.get(McpClient.McpClient)));
        const tools = Record.fromIterableBy(yield* client.listTools(), Struct.get('name'));
        const tool = (name: string) => Effect.fromOption(Record.get(tools, name), () => SearchError.from({ _tag: 'Missing' }, 'Atelier tool', { query: name, candidates: Record.keys(tools) })());
        const [opening, script, view] = yield* Effect.orDie(Effect.all([tool('applications'), tool('execute_script'), tool('view')]));
        const { handle } = yield* client.callTool({ tool: opening, arguments: { action: 'open', application, activate: false }, schema: Opened });
        return {
            run: <S extends Schema.Top>(code: string, schema: S) => client.callTool({ tool: script, arguments: { handle, code }, schema: Reply }).pipe(Effect.flatMap(({ result }) => Schema.decodeEffect(schema)(result))),
            view: (id: string) => client.callTool({ tool: view, arguments: { handle, of: 'object', id } }),
        };
    }),
}) {
    static readonly layer = (application: string) => Layer.effect(AtelierSession, AtelierSession.make(application));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AtelierSession };
