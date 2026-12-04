import { homedir } from 'node:os';
import { join } from 'node:path';
import { readCatalogs } from '@rasm/adobe-installation/catalogs.node';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences.node';
import { ProductRegistry } from '@rasm/adobe-installation/registry.node';
import { Report, Row } from '@rasm/agent-report';
import { Target } from '@rasm/application-tools/target';
import { readShortcuts as illustratorShortcuts } from '@rasm/illustrator/workspace/shortcuts.node';
import { readShortcuts as indesignShortcuts } from '@rasm/indesign/workspace/shortcuts.node';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import type { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Server } from '@rasm/mcp/server';
import { readShortcuts as photoshopShortcuts } from '@rasm/photoshop/workspace/shortcuts.node';
import { UxpLogs } from '@rasm/uxp/logs';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Cache, Config, Context, Duration, Effect, Exit, FileSystem, HashMap, Layer, Option, Predicate, Record } from 'effect';
import { McpSchema } from 'effect/ai';
import { Flag, GlobalFlag } from 'effect/cli';

// --- [TYPES] ---------------------------------------------------------------------------

type Listed = Effect.Success<ApplicationCatalog['Service']['entries']>[number];
type ToolSpecs = Parameters<typeof InterfaceDescription.applyTools>[1];

// --- [TABLES] --------------------------------------------------------------------------

const SHORTCUTS: Record.ReadonlyRecord<
    string,
    (
        row: Listed,
    ) => Effect.Effect<
        { readonly rows: readonly (readonly [string, HashMap.HashMap.Value<ToolSpecs['tools']>])[]; readonly toolbar?: readonly string[] },
        Effect.Error<ReturnType<typeof photoshopShortcuts | typeof illustratorShortcuts | typeof indesignShortcuts>>,
        Effect.Services<ReturnType<typeof photoshopShortcuts | typeof illustratorShortcuts | typeof indesignShortcuts>>
    >
> = {
    [UxpManifest.hosts.PS.product]: (row) => Effect.map(photoshopShortcuts(row), ({ rows, toolbar }) => ({ rows, toolbar: toolbar.flat() })),
    [UxpManifest.hosts.AI.product]: illustratorShortcuts,
    [UxpManifest.hosts.ID.product]: indesignShortcuts,
};

// --- [SERVICES] ------------------------------------------------------------------------

class Applications extends Context.Service<Applications>()('@rasm/atelier/applications', {
    make: Effect.gen(function* () {
        const [catalog, files] = yield* Effect.all([ApplicationCatalog, FileSystem.FileSystem]);
        const declared = yield* Cache.makeWith(read, { capacity: Number.POSITIVE_INFINITY, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
        return {
            toolbar: (row: Listed) => Cache.get(declared, row),
            logs: (row: Listed) => Effect.provideService(UxpLogs.folders(row), FileSystem.FileSystem, files),
            route: Effect.fnUntraced(function* <P extends { readonly application: UxpPeer['application'] }>(peers: Array.NonEmptyReadonlyArray<P>) {
                const [handle, known] = yield* Effect.all([Server.Handle.current, catalog.byBundle]);
                const targeted = yield* Effect.transposeOption(Option.map(handle, (state) => state.get(Target)));
                const held = Option.flatMap(targeted, (state) => state.held);
                const target = held.pipe(
                    Option.flatMap(({ bundle }) => Record.get(known, bundle)),
                    Option.flatMap((row) => Array.findFirst(peers, UxpPeer.runsIn(row))),
                );
                const names = Array.dedupe(peers.map(({ application }) => (Predicate.isString(application) ? application : Option.match(Record.get(known, application.href), { onNone: () => application.href, onSome: ({ name }) => name }))));
                const rows = names.map((name) => new Row({ head: [name], call: Target.open(name) }));
                return yield* Effect.fromOption(target, () => McpSchema.InvalidParams.make({ message: Report.text(new Report({ rows: [new Row({ head: ['target runs no plugin serving this call'] }), new Row({ head: ['serving:'], rows })] })) }));
            }),
        };
    }),
}) {
    static readonly Registry = GlobalFlag.Setting('registry')({
        flag: Flag.File('registry').pipe(Flag.withFallbackConfig(Config.String('registry')), Flag.withDefault('/Library/Application Support/Adobe/caps/hdpim.db'), Flag.withDescription('Adobe registry database of installed applications')),
    });
    static readonly layer = Layer.effect(Applications, Applications.make).pipe(Layer.provideMerge(ApplicationCatalog.layer(ProductRegistry.fromInstallations)), Layer.provideMerge([Layer.effect(ProductRegistry, Applications.Registry), Layer.succeed(PreferencesFolder, join(homedir(), 'Library', 'Preferences'))]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (row: Listed) {
    const [shortcuts, catalogued] = yield* Effect.all([Effect.transposeOption(Option.map(Record.get(SHORTCUTS, row.product), (reader) => reader(row))), readCatalogs(row)], { concurrency: 'unbounded' });
    const held = Option.getOrUndefined(shortcuts);
    const declaration: ToolSpecs = {
        tools: Array.reduce([...(held?.rows ?? []), ...catalogued], HashMap.empty<string, HashMap.HashMap.Value<ToolSpecs['tools']>>(), (acc, [key, tool]) => HashMap.set(acc, key, { ...tool, ...Option.getOrUndefined(HashMap.get(acc, key)) })),
        ...(held?.toolbar === undefined ? {} : { toolbar: held.toolbar }),
    };
    return declaration;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Applications };
