import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layerUndici } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { McpConfig } from '@rasm/mcp/config';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Context, Effect, Layer, Option, Record, Schedule, Schema, Struct, UndefinedOr } from 'effect';
import { McpClient, McpProtocol } from 'effect/ai';
import { searchForWorkspaceRoot } from 'vite';

// --- [TYPES] ---------------------------------------------------------------------------

const Notices = Schema.Struct({ notices: Schema.optionalKey(Schema.Array(Schema.Json)) });
const Opened = Schema.Struct({ handle: Schema.NonEmptyString });
const Result = Schema.Struct({ result: Schema.optionalKey(Schema.Json) });
const Reply = Result.pipe(Schema.fieldsAssign({ early: Schema.optionalKey(Schema.Struct({ call: Schema.Int })) }));

class AtelierSession extends Context.Service<AtelierSession>()('@rasm/testing-adobe/atelier-session/AtelierSession', {
    make: Effect.fnUntraced(function* (application: string) {
        const config = pathToFileURL(join(searchForWorkspaceRoot(import.meta.dirname), 'plugins', 'shared', 'adobe', '.mcp.json'));
        const url = yield* McpConfig.serverUrl(config, 'atelier').pipe(Effect.provide(layer), Effect.orDie);
        const client = yield* McpClient.layerHttp({ name: '@rasm/testing-adobe', version: '0.1.0', url: url.href, protocol: McpProtocol.v2026_07_28 }).pipe(Layer.provide(layerUndici), Layer.build, Effect.map(Context.get(McpClient.McpClient)));
        const tools = Record.fromIterableBy(yield* client.listTools(), Struct.get('name'));
        const tool = (name: string) => Effect.fromOption(Record.get(tools, name), () => SearchError.from({ _tag: 'Missing' }, 'Atelier tool', { query: name, candidates: Record.keys(tools) })());
        const [opening, script, view] = yield* Effect.orDie(Effect.all([tool('applications'), tool('execute_script'), tool('view')]));
        const { handle } = yield* client.callTool({ tool: opening, arguments: { action: 'open', application, activate: false }, schema: Opened });

        const awaitFinished = (ended: number) =>
            client.callTool({ tool: opening, arguments: { handle, application }, schema: Notices }).pipe(
                Effect.map(({ notices = [] }) => Array.findFirst(notices, (notice) => Option.filter(decodeFinished(notice), ({ finished: { call } }) => call === ended))),
                Effect.repeat({ until: Option.isSome, schedule: Schedule.spaced('500 millis') }),
                Effect.flatMap(Effect.fromOption),
                Effect.flatMap(({ finished }) => Effect.fromOption(Option.fromUndefinedOr(finished.result), () => new Cause.UnknownError(finished, finished.text?.join('\n') ?? 'script ended without a result'))),
            );

        const run = <S extends Schema.Top>(code: string, schema: S) =>
            client.callTool({ tool: script, arguments: { handle, code }, schema: Reply }).pipe(
                Effect.flatMap(({ early, ...reply }) => UndefinedOr.match(early, { onUndefined: () => Effect.succeed(reply), onDefined: ({ call }) => awaitFinished(call) })),
                Effect.flatMap(({ result }) => Schema.decodeEffect(schema)(result)),
            );

        yield* run('return true;', Schema.Boolean);
        return { run, view: (id: string) => client.callTool({ tool: view, arguments: { handle, of: 'object', id } }) };
    }),
}) {
    static readonly layer = (application: string) => Layer.effect(AtelierSession, AtelierSession.make(application));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFinished = Schema.decodeUnknownOption(Schema.Struct({ finished: Schema.Struct({ call: Schema.Int, result: Schema.optionalKey(Result), text: Schema.optionalKey(Schema.Array(Schema.String)) }) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AtelierSession };
