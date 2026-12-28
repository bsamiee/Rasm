import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import type { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Handle } from '@rasm/mcp/handle';
import { LogFile } from '@rasm/telemetry/logs/file';
import { Effect, Option, Predicate, Schema } from 'effect';
import type { Tool } from 'effect/ai';
import { Target } from '#/target';
import { TargetState } from '#/target-state';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Folders = (typeof AutomationRpcs.Diagnostics.payloadSchema.Type)['folders'];
const decodeInstance = Schema.decodeOption(Instance.fields.instance);

// --- [OPERATIONS] ----------------------------------------------------------------------

const diagnostics = ({ logFolders = () => Effect.succeed([]), serverLogFolders = [] }: { readonly logFolders?: ((application: typeof ApplicationCatalog.Application.Type) => Effect.Effect<Folders, Error>) | undefined; readonly serverLogFolders?: Folders | undefined }) =>
    Effect.fnUntraced(function* ({ application, ...query }: Tool.Parameters<(typeof AutomationTools)['tools']['diagnostics']>) {
        const [client, handle, { findUnclaimed }, { logEntries }] = yield* Effect.all([AutomationClient, Handle, Target, AutomationTools.Limits]);
        const subject = yield* Option.match(Option.fromUndefinedOr(application), {
            onNone: () => Effect.succeed({ folders: serverLogFolders.map((folder) => ({ glob: LogFile.glob, ...folder })) }),
            onSome: Effect.fnUntraced(function* (address) {
                const row = yield* findUnclaimed(address);
                const [instances, state, folders] = yield* Effect.all([Effect.option(client.instances.get), handle.get(TargetState.Current), logFolders(row)]);
                const matched = Option.match(instances, { onNone: () => [], onSome: (listed) => state.matching(listed, row).matched });
                const instance = Option.firstSomeOf([
                    decodeInstance(address),
                    Option.filter(state.selected, (selected) => selected.bundle === row.url.href).pipe(Option.map(({ instance }) => instance)),
                    Option.liftPredicate(matched, Predicate.isTupleOf(1)).pipe(Option.map(([{ instance }]) => instance)),
                ]);
                return { application: { url: row.url, ...instance.pipe(Option.bindTo('instance'), Option.getOrUndefined) }, folders };
            }),
        });
        return yield* client.diagnostics({ limit: logEntries, ...query, ...subject });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { diagnostics };
