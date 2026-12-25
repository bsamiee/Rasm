import { AutomationClient } from '@rasm/macos-automation/client';
import type { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Cli } from '@rasm/mcp/cli.node';
import { ServerHandle } from '@rasm/mcp/server';
import { Array, Context, Effect, Option, Path, Schema, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

const Logs = Context.Reference<(row: Effect.Success<typeof Target.current>['row']) => Effect.Effect<(typeof AutomationRpcs.Diagnostics.payloadSchema.Type)['folders'], Error>>('@rasm/automation-tools/handlers/diagnostics/Logs', { defaultValue: () => () => Effect.succeed([]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecord = Schema.decodeUnknownEffect(Schema.fromJsonString(Tools.LogRecord));
const Diagnostics = {
    Logs,
    run: Effect.fnUntraced(function* ({ application, ...query }: Tool.Parameters<typeof Tools.diagnostics>) {
        const [server, { logs: logFolder }, path] = yield* Effect.all([AutomationClient, Cli, Path.Path]);
        const read = yield* UndefinedOr.match(application, {
            onUndefined: () => Effect.map(path.toFileUrl(logFolder), (url) => ({ folders: [{ url, glob: '*.log' }] })),
            onDefined: Effect.fnUntraced(function* (given: string) {
                const [row, handle, logs] = yield* Effect.all([Target.resolve(given), ServerHandle, Logs]);
                const [rows, target, folders] = yield* Effect.all([SubscriptionRef.get(server.running), handle.get(Target), logs(row)]);
                return { application: { url: row.url, ...Array.head(target.matching(rows)(row).matched).pipe(Option.map(Struct.pick(['instance'])), Option.getOrUndefined) }, folders };
            }),
        });
        const reply = yield* server.diagnostics({ ...query, ...read });
        const logs = yield* Effect.forEach(reply.logs, ({ file, text }) =>
            decodeRecord(text).pipe(
                Effect.orElseSucceed(() => text),
                Effect.map((entry) => ({ file, entry })),
            ),
        );
        return { ...reply, logs };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Diagnostics };
