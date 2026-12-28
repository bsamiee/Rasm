import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Handle } from '@rasm/mcp/handle';
import { LogFile } from '@rasm/telemetry/logs/file';
import { Array, Effect, Option, Predicate, Result, Schema, Struct, UndefinedOr } from 'effect';
import type { Tool } from 'effect/ai';
import { Target } from '#/target';
import { TargetState } from '#/target-state';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Folders = (typeof AutomationRpcs.Diagnostics.payloadSchema.Type)['folders'];
const decodeInstance = Schema.decodeOption(Instance.fields.instance);

// --- [OPERATIONS] ----------------------------------------------------------------------

const diagnostics = ({ logFolders = () => Effect.succeed([]), serverLogFolders = [] }: { readonly logFolders?: ((application: typeof ApplicationCatalog.Application.Type) => Effect.Effect<Folders, Error>) | undefined; readonly serverLogFolders?: Folders | undefined }) =>
    Effect.fnUntraced(function* ({ application, ...query }: NonNullable<Tool.Parameters<(typeof AutomationTools)['tools']['inspect']>['diagnostics']>) {
        const [client, handle, { findUnclaimed }, { logEntries }] = yield* Effect.all([AutomationClient, Handle, Target, AutomationTools.Limits]);
        const options = { limit: logEntries, ...query };
        return yield* UndefinedOr.match(application, {
            onUndefined: () => client.diagnostics({ ...options, folders: serverLogFolders.map((folder) => ({ glob: LogFile.glob, ...folder })) }),
            onDefined: Effect.fnUntraced(function* (address) {
                const row = yield* findUnclaimed(address);
                const state = yield* handle.get(TargetState.Current);
                const exact = Option.orElse(decodeInstance(address), () =>
                    state.selected.pipe(
                        Option.filter(({ bundle }) => bundle === row.url.href),
                        Option.map(Struct.get('instance')),
                    ),
                );
                const [instance, folders] = yield* Effect.all(
                    [
                        Option.match(exact, { onSome: Effect.succeedSome, onNone: () => Effect.map(client.instances.get, (listed) => Option.liftPredicate(state.matching(listed, row).matched, Predicate.isTupleOf(1)).pipe(Option.map(([each]) => each.instance))) }).pipe(Effect.result),
                        AutomationError.toResult(logFolders(row)),
                    ],
                    { concurrency: 'unbounded' },
                );
                const report = yield* client.diagnostics({ ...options, application: { url: row.url, ...Result.getSuccess(instance).pipe(Option.flatten, Option.bindTo('instance'), Option.getOrUndefined) }, folders: Result.getOrElse(folders, () => []) });
                return { ...report, unreadable: [...Array.getFailures([instance, folders]), ...report.unreadable] };
            }),
        });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { diagnostics };
