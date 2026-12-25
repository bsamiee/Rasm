import type { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import type { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import type { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import type { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { SearchError } from '@rasm/search/errors';
import { Context, Effect, Option, Struct } from 'effect';
import type { Tool } from 'effect/ai';
import type { Rpc, RpcGroup } from 'effect/rpc';
import type { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Application = typeof ApplicationCatalog.Application.Type;

const Integration = Context.Reference<{
    readonly script: { readonly description: string; readonly run: (target: { readonly row: Application; readonly live: typeof Instance.Watched.Type }, code: string) => Effect.Effect<Tool.Success<typeof Tools.execute_script>, Error, AutomationClient> };
    readonly render?: (application: Application, id: string) => Effect.Effect<{ readonly image: Uint8Array; readonly title: string }, Error>;
    readonly logs: (application: Application) => Effect.Effect<(typeof AutomationRpcs.Diagnostics.payloadSchema.Type)['folders'], Error>;
    readonly source: (application: Application) => Effect.Effect<Option.Option<{ readonly [Request in RpcGroup.Rpcs<typeof InterfaceDescription.Rpcs> as Request['_tag']]: (payload: Rpc.Payload<Request>) => Effect.Effect<Rpc.Success<Request>, Error> }>, Error>;
}>('@rasm/automation-tools/integration/Integration', {
    defaultValue: () => ({
        script: {
            description: 'code is the direct parameter of the script command in the target dictionary',
            run: Effect.fnUntraced(function* ({ row, live }, code) {
                const client = yield* AutomationClient;
                const { script, command } = yield* client.dictionary({ url: row.url });
                yield* Effect.fromOption(script, () => SearchError.from({ _tag: 'Missing' }, `script command in the dictionary of ${row.name}`, { candidates: command.map(Struct.get('name')) })());
                const { reply, ...ran } = yield* client.execute({ instance: live.instance, arguments: { direct: code } });
                return { result: Option.some(reply), ...ran };
            }),
        },
        logs: () => Effect.succeed([]),
        source: () => Effect.succeedNone,
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Integration };
