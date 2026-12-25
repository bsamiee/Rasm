import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { AutomationClient } from '@rasm/macos-automation/client';
import type { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Handle } from '@rasm/mcp/handle';
import { LogFile } from '@rasm/telemetry/logs/file';
import { Array, Effect, Option, Struct } from 'effect';
import type { Tool } from 'effect/ai';
import { Target } from '#/target';
import { TargetState } from '#/target-state';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Folders = (typeof AutomationRpcs.Diagnostics.payloadSchema.Type)['folders'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const diagnostics = ({ logFolders = () => Effect.succeed([]), serverLogFolders = [] }: { readonly logFolders?: ((application: typeof ApplicationCatalog.Application.Type) => Effect.Effect<Folders, Error>) | undefined; readonly serverLogFolders?: Folders | undefined }) =>
    Effect.fnUntraced(function* ({ application, ...query }: Tool.Parameters<(typeof AutomationTools)['tools']['diagnostics']>) {
        const [client, handle, { findUnclaimed }, { logEntries }] = yield* Effect.all([AutomationClient, Handle, Target, AutomationTools.Limits]);
        const installation = yield* Option.fromUndefinedOr(application).pipe(Option.map(findUnclaimed), Effect.transposeOption);
        const subject = yield* Option.match(installation, {
            onNone: () => Effect.succeed({ folders: serverLogFolders.map((folder) => ({ glob: LogFile.glob, ...folder })) }),
            onSome: Effect.fnUntraced(function* (row) {
                const [instances, state, folders] = yield* Effect.all([client.instances.get, handle.get(TargetState.Current), logFolders(row)]);
                return { application: { url: row.url, ...Array.head(state.matching(instances, row).matched).pipe(Option.map(Struct.pick(['instance'])), Option.getOrUndefined) }, folders };
            }),
        });
        return yield* client.diagnostics({ limit: logEntries, ...query, ...subject });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { diagnostics };
