import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { AutomationClient } from '@rasm/macos-automation/client';
import type { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Handle } from '@rasm/mcp/handle';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import type { Tool } from 'effect/ai';
import { Target } from '#/target';
import { TargetState } from '#/target-state';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Folders = (typeof AutomationRpcs.Diagnostics.payloadSchema.Type)['folders'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEntry = Schema.decodeUnknownOption(Schema.fromJsonString(AutomationTools.LogRecord));

const diagnostics = ({ logs = () => Effect.succeed([]), serverLogs = [] }: { readonly logs?: ((application: typeof ApplicationCatalog.Application.Type) => Effect.Effect<Folders, Error>) | undefined; readonly serverLogs?: Folders | undefined }) =>
    Effect.fnUntraced(function* ({ application, ...query }: Tool.Parameters<(typeof AutomationTools)['tools']['diagnostics']>) {
        const [client, handle, { findUnclaimed }] = yield* Effect.all([AutomationClient, Handle, Target]);
        const named = yield* Option.fromUndefinedOr(application).pipe(Option.map(findUnclaimed), Effect.transposeOption);
        const subject = yield* Option.match(named, {
            onNone: () => Effect.succeed({ folders: serverLogs }),
            onSome: Effect.fnUntraced(function* (row) {
                const [instances, state, folders] = yield* Effect.all([client.instances.get, handle.get(TargetState.Current), logs(row)]);
                return { application: { url: row.url, ...Array.head(state.matching(instances, row).matched).pipe(Option.map(Struct.pick(['instance'])), Option.getOrUndefined) }, folders };
            }),
        });
        const reply = yield* client.diagnostics({ ...query, ...subject });
        return { ...reply, logs: reply.logs.map(({ file, text }) => ({ file, entry: Option.getOrElse(decodeEntry(text), () => text) })) };
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { diagnostics };
