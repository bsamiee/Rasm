import { pathToFileURL } from 'node:url';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Cli } from '@rasm/mcp/cli';
import { Server } from '@rasm/mcp/server';
import { Array, Context, Effect, Option, Schema, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [SERVICES] ------------------------------------------------------------------------

const Logs = Context.Reference<(row: Effect.Success<typeof Target.current>['row']) => Effect.Effect<(typeof AutomationClient.Diagnostics.Type)['folders'], Error>>('@rasm/automation-tools/diagnostics/Logs', { defaultValue: () => () => Effect.succeed([]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecord = Schema.decodeUnknownEffect(Schema.fromJsonString(Tools.diagnostics.successSchema.fields.logs.value.fields.entry.members[0]));
const Diagnostics = {
    Logs,
    run: Effect.fnUntraced(function* ({ application, ...query }: Tool.Parameters<typeof Tools.diagnostics>) {
        const [server, { logs: logFolder }] = yield* Effect.all([AutomationClient, Cli]);
        const read = yield* UndefinedOr.match(application, {
            onUndefined: () => Effect.succeed({ folders: [{ url: pathToFileURL(logFolder), glob: '*.log' }] }),
            onDefined: Effect.fnUntraced(function* (given: string) {
                const [row, handle, logs] = yield* Effect.all([Target.resolve(given), Server.Handle, Logs]);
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
