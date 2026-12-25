import { AutomationClient } from '@rasm/macos-automation/client';
import { Cli } from '@rasm/mcp/cli.node';
import { ServerHandle } from '@rasm/mcp/server';
import { Array, Effect, Option, Path, Schema, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { Integration } from '#/integration';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEntry = Schema.decodeUnknownOption(Schema.fromJsonString(Tools.LogRecord));

const ownLogs = Effect.gen(function* () {
    const [path, { logs }] = yield* Effect.all([Path.Path, Cli]);
    return { folders: [{ url: yield* path.toFileUrl(logs), glob: '*.log' }] };
});
const applicationLogs = Effect.fnUntraced(function* (application: string) {
    const [row, { running }, { logs }, handle] = yield* Effect.all([Target.resolve(application), AutomationClient, Integration, ServerHandle]);
    const [rows, target, folders] = yield* Effect.all([SubscriptionRef.get(running), handle.get(Target), logs(row)]);
    return { application: { url: row.url, ...Array.head(target.matching(rows)(row).matched).pipe(Option.map(Struct.pick(['instance'])), Option.getOrUndefined) }, folders };
});

const diagnostics = Effect.fnUntraced(function* ({ application, ...query }: Tool.Parameters<typeof Tools.diagnostics>) {
    const subject = yield* UndefinedOr.match(application, { onUndefined: () => ownLogs, onDefined: applicationLogs });
    const reply = yield* AutomationClient.use((server) => server.diagnostics({ ...query, ...subject }));
    return { ...reply, logs: reply.logs.map(({ file, text }) => ({ file, entry: Option.getOrElse(decodeEntry(text), () => text) })) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { diagnostics };
