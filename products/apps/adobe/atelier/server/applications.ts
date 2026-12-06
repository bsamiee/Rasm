import { homedir } from 'node:os';
import { join } from 'node:path';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences';
import { ProductRegistry } from '@rasm/adobe-installation/registry';
import { readToolCatalog } from '@rasm/adobe-installation/tool-catalog';
import { Report } from '@rasm/agent-report';
import { Target } from '@rasm/application-tools/target';
import { readShortcuts as illustratorShortcuts } from '@rasm/illustrator/workspace/shortcuts.node';
import { readShortcuts as indesignShortcuts } from '@rasm/indesign/workspace/shortcuts.node';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import type { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Server } from '@rasm/mcp/server';
import { readShortcuts as photoshopShortcuts } from '@rasm/photoshop/workspace/shortcuts.node';
import { findUxpLogs } from '@rasm/uxp/logs';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPeer } from '@rasm/uxp/peer';
import { Array, Cache, Cause, Config, Context, Duration, Effect, Exit, FileSystem, Function, HashMap, Layer, Option, Predicate, Record } from 'effect';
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
        const readByKey = Effect.fnUntraced(function* ({ href }: { readonly href: string; readonly version: Option.Option<string> }) {
            const bundles = yield* catalog.byBundle;
            const listed = yield* Effect.fromOption(Record.get(bundles, href), () => new Cause.NoSuchElementError(`application ${href}: not listed`));
            return yield* read(listed);
        });
        const declared = yield* Cache.makeWith(readByKey, { capacity: 64, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) });
        return {
            toolbar: (row: Listed) => Cache.get(declared, { href: row.url.href, version: Option.firstSomeOf([row.build, row.version]) }),
            logs: (row: Listed) => Effect.provideService(findUxpLogs(row), FileSystem.FileSystem, files),
            route: Effect.fnUntraced(function* <P extends { readonly application: UxpPeer['application'] }>(peers: Array.NonEmptyReadonlyArray<P>) {
                const [handle, known] = yield* Effect.all([Server.Handle.current, catalog.byBundle]);
                const targeted = yield* Effect.transposeOption(handle.pipe(Option.map((state) => state.get(Target))));
                const selected = Option.flatMap(targeted, (state) => state.held);
                const target = selected.pipe(
                    Option.flatMap(({ bundle }) => Record.get(known, bundle)),
                    Option.flatMap((row) => Array.findFirst(peers, UxpPeer.runsIn(row))),
                );
                const names = Array.dedupe(peers.map(({ application }) => (Predicate.isString(application) ? application : Option.match(Record.get(known, application.href), { onNone: () => application.href, onSome: ({ name }) => name }))));
                const rows = names.map((name) => ({ head: [name], call: Target.open(name) }));
                return yield* Effect.fromOption(target, () => McpSchema.InvalidParams.make({ message: new Report({ rows: [{ head: ['target runs no plugin serving this call'] }, { head: ['serving:'], rows }] }).render() }));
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
    const [shortcuts, catalogued] = yield* Effect.all([Record.get(SHORTCUTS, row.product).pipe(Option.map(Function.apply(row)), Effect.transposeOption), readToolCatalog(row)], { concurrency: 'unbounded' });
    const found = Option.getOrUndefined(shortcuts);
    const declaration: ToolSpecs = {
        tools: Array.reduce([...(found?.rows ?? []), ...catalogued], HashMap.empty<string, HashMap.HashMap.Value<ToolSpecs['tools']>>(), (acc, [key, tool]) => HashMap.set(acc, key, { ...tool, ...acc.pipe(HashMap.get(key), Option.getOrUndefined) })),
        ...(found?.toolbar === undefined ? {} : { toolbar: found.toolbar }),
    };
    return declaration;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Applications };
