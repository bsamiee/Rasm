import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Report, Row } from '@rasm/agent-report';
import { Target } from '@rasm/application-tools/target';
import { readCatalogs } from '@rasm/creative-cloud-installation/catalogs.node';
import { PreferencesFolder } from '@rasm/creative-cloud-installation/preferences.node';
import { InstalledProduct, ProductRegistry } from '@rasm/creative-cloud-installation/registry.node';
import { readShortcuts as illustratorShortcuts } from '@rasm/illustrator/workspace/shortcuts.node';
import { readShortcuts as indesignShortcuts } from '@rasm/indesign/workspace/shortcuts.node';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Installed } from '@rasm/macos-automation/application/installed';
import type { ToolDeclaration } from '@rasm/macos-automation/interface/description';
import { setting } from '@rasm/mcp/cli';
import { Handle } from '@rasm/mcp/server';
import type { Upstream } from '@rasm/mcp/upstream';
import { readShortcuts as photoshopShortcuts } from '@rasm/photoshop/workspace/shortcuts.node';
import { Link } from '@rasm/rpc/link';
import { Unmatched } from '@rasm/search/unmatched';
import { UXP_HOSTS } from '@rasm/uxp/manifest';
import { Array, Cache, Context, Duration, Effect, Exit, FileSystem, Function, flow, HashMap, Layer, Option, Order, Predicate, Record, Result, Schema, String, Struct, SubscriptionRef } from 'effect';
import { McpSchema } from 'effect/ai';
import { Flag } from 'effect/cli';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORDS = new Intl.Segmenter('en', { granularity: 'word' });

// --- [TABLES] --------------------------------------------------------------------------

const SHORTCUTS: Record.ReadonlyRecord<string, typeof photoshopShortcuts | typeof illustratorShortcuts | typeof indesignShortcuts> = { [UXP_HOSTS.PS.product]: photoshopShortcuts, [UXP_HOSTS.AI.product]: illustratorShortcuts, [UXP_HOSTS.ID.product]: indesignShortcuts };

// --- [SERVICES] ------------------------------------------------------------------------

class ToolDeclarations extends Context.Service<ToolDeclarations, (product: InstalledProduct) => Effect.Effect<ToolDeclaration, Effect.Error<ReturnType<typeof read>>>>()('@rasm/atelier/applications/ToolDeclarations') {
    static readonly layer = Layer.effect(
        ToolDeclarations,
        Effect.map(
            Cache.makeWith((product: InstalledProduct) => read(product), { capacity: Number.POSITIVE_INFINITY, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) }),
            (cache) => (product: InstalledProduct) => Cache.get(cache, product),
        ),
    );
}
class Applications extends Context.Service<Applications>()('@rasm/atelier/applications', {
    make: Effect.gen(function* () {
        const [installed, tools, files] = yield* Effect.all([SubscriptionRef.make<readonly InstalledProduct[]>([]), ToolDeclarations, FileSystem.FileSystem]);
        const folder = join(homedir(), 'Library', 'Logs', 'Adobe');
        const byBundle = Function.memoize((rows: readonly InstalledProduct[]) => Record.fromIterableBy(rows, ({ url }) => url.href));
        const find = ({ url, name }: Pick<InstalledProduct, 'url' | 'name'>) =>
            Effect.flatMap(SubscriptionRef.get(installed), (rows) => Effect.fromOption(Record.get(byBundle(rows), url.href), () => Unmatched.of({ subject: 'installed Adobe application', query: Option.some(name), candidates: rows.map(Struct.get('name')) })));
        return {
            installed,
            find,
            toolbar: flow(find, Effect.flatMap(tools)),
            logs: Effect.fnUntraced(function* (row: Pick<InstalledProduct, 'url' | 'name'>) {
                const { name, version } = yield* find(row);
                const held = yield* files.readDirectory(folder).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
                const named = words(name);
                const matching = held.filter((each) => words(each).isSubsetOf(named));
                return yield* Array.match(matching, {
                    onEmpty: () => Effect.succeed([]),
                    onNonEmpty: (folders) => {
                        const host = join(folder, Array.max(folders, Order.mapInput(Order.Number, String.length)));
                        const build = join(host, version.split('.').slice(0, 2).join('.'));
                        return Effect.map(files.exists(build), (versioned) => [{ url: pathToFileURL(versioned ? build : host), glob: 'UXPLogs_*.log' }]);
                    },
                });
            }),
            route: Effect.fnUntraced(function* (peers: Array.NonEmptyReadonlyArray<Upstream['peer']>) {
                const [handle, known] = yield* Effect.all([Handle.current, SubscriptionRef.get(installed)]);
                const targeted = yield* Effect.transposeOption(Option.map(handle, (state) => state.get(Target)));
                const held = Option.flatMap(targeted, (state) => state.held);
                const target = held.pipe(
                    Option.flatMap(({ bundle }) => Record.get(byBundle(known), bundle)),
                    Option.flatMap((row) => Array.findFirst(peers, Link.runsIn(row))),
                );
                const names = Array.dedupe(peers.map(({ application }) => (Predicate.isString(application) ? application : Option.match(Record.get(byBundle(known), application.href), { onNone: () => application.href, onSome: ({ name }) => name }))));
                const rows = names.map((name) => new Row({ head: [name], call: Target.open(name) }));
                return yield* Effect.fromOption(target, () => McpSchema.InvalidParams.make({ message: Report.text(new Report({ rows: [new Row({ head: ['target runs no plugin serving this call'] }), new Row({ head: ['serving:'], rows })] })) }));
            }),
        };
    }),
}) {
    static readonly Registry = setting('registry', Schema.String, Flag.withDefault('/Library/Application Support/Adobe/caps/hdpim.db'), 'Creative Cloud registry database listing the Adobe applications it installed');
    static readonly fromInstallations = Effect.fnUntraced(function* (offered: readonly Installation[]) {
        const [rows, entries] = yield* Effect.all([InstalledProduct.fromInstallations(offered), Installed.fromInstallations(offered)]);
        yield* Applications.use(({ installed }) => SubscriptionRef.set(installed, rows));
        const listed = Record.fromIterableBy(entries, ({ url }) => url.href);
        return Array.filterMap(rows, ({ url, product, channel, version, build }) =>
            Result.fromOption(
                Option.map(Record.get(listed, url.href), (entry) => ({ ...entry, product, facts: { product, channel, version, ...Record.getSomes({ build }) } })),
                Function.constVoid,
            ),
        );
    });
    static readonly layer = Layer.effect(Applications, Applications.make).pipe(Layer.provide(ToolDeclarations.layer), Layer.provideMerge([Layer.effect(ProductRegistry, Applications.Registry), Layer.succeed(PreferencesFolder, join(homedir(), 'Library', 'Preferences'))]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (product: InstalledProduct) {
    const [shortcuts, catalogued] = yield* Effect.all([Effect.transposeOption(Option.map(Record.get(SHORTCUTS, product.product), (reader) => reader(product))), readCatalogs(product)], { concurrency: 'unbounded' });
    const { rows, toolbar } = Option.getOrElse(shortcuts, () => ({ rows: [], toolbar: [] }));
    const declaration: ToolDeclaration = { tools: Array.reduce([...rows, ...catalogued], HashMap.empty<string, HashMap.HashMap.Value<ToolDeclaration['tools']>>(), (held, [key, tool]) => HashMap.set(held, key, { ...tool, ...Option.getOrUndefined(HashMap.get(held, key)) })), toolbar };
    return declaration;
});
const words = (text: string) => new Set(Array.filterMap(WORDS.segment(text), ({ isWordLike, segment }) => (isWordLike === true ? Result.succeed(segment) : Result.failVoid)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Applications };
