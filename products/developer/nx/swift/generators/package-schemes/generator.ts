import { dirname, join } from 'node:path';
import { globAsync, readJson, type Tree, updateJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { runtime } from '@rasm/nx/runtime';
import { run } from '@rasm/process/run';
import { Array, Cache, Cause, Effect, Equal, Option, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

interface SchemeMember {
    readonly entry: Xml.Element;
    readonly id: string;
    readonly container: string;
    readonly folder: string;
}

// --- [MODELS] --------------------------------------------------------------------------

const ContainerPath = Schema.TemplateLiteralParser(['container:', Schema.String]);
class PackageDump extends Schema.Opaque<PackageDump>()(Schema.Struct({ targets: Schema.Array(Schema.Struct({ name: Schema.String, type: Schema.String })) })) {}
const PackageDumpJson = Schema.fromJsonString(PackageDump);
const BuildableReferences = Schema.Array(Schema.Struct({ attributes: Schema.Struct({ BlueprintIdentifier: Schema.String, ReferencedContainer: ContainerPath }) }));
const TestPlanReference = Schema.Struct({ attributes: Schema.Struct({ reference: ContainerPath, default: Schema.optionalKey(Schema.String) }) });
const Plan = Schema.Struct({ testTargets: Schema.Array(Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) });
const TestTarget = Schema.Struct({ target: Schema.Struct({ containerPath: ContainerPath, name: Schema.String }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const dump = (cwd: string) => (folder: string) => run(['swift', 'package', '--package-path', folder, '--experimental-skip-acquiring-lock', 'dump-package'], { cwd }).pipe(Effect.flatMap(({ stdout }) => Schema.decodeEffect(PackageDumpJson)(stdout)));

const selectEvents = (events: readonly Xml.Event[], ...path: readonly string[]) => Stream.fromIterable(events).pipe(Stream.pipeThroughChannel(Xml.elements(['Scheme', ...path])), Stream.runCollect);

const syncPackageScheme = Effect.fnUntraced(function* <E>(tree: Tree, dumped: (folder: string) => Effect.Effect<PackageDump, E>, file: string, events: readonly Xml.Event[], members: readonly SchemeMember[]) {
    const base = join(file, '..', '..', '..', '..');
    const packages = yield* Effect.forEach(Record.values(Array.groupBy(members, Struct.get('folder'))), ([first]) => Effect.map(dumped(first.folder), ({ targets }) => ({ ...first, targets })));
    const declared = packages.flatMap(({ entry, container, folder, targets }) => targets.map(({ name, type }) => ({ name, type, container, template: entry, id: join(folder, name) })));
    const held = new Map(members.map(({ id, entry }) => [id, entry]));
    const listed = declared.filter(({ type }) => type === 'regular' || type === 'executable').map(({ id, name, template }) => ({ id, name, entry: held.get(id) ?? template }));
    const [start, end] = [events.findIndex((event) => event._tag === 'StartElement' && event.name === 'BuildActionEntries') + 1, events.findIndex((event) => event._tag === 'EndElement' && event.name === 'BuildActionEntries')];
    const [lead, trail] = [events.slice(start, start + 1).filter(Predicate.isTagged('Text')), events.slice(end - 1, end).filter(Predicate.isTagged('Text'))];
    const restated = listed.flatMap(({ name, entry }) => [
        ...lead,
        ...Xml.toEvents(entry).map((event) => (event._tag === 'StartElement' && event.name === 'BuildableReference' && event.attributes['BlueprintIdentifier'] !== name ? { ...event, attributes: { ...event.attributes, BlueprintIdentifier: name, BuildableName: name, BlueprintName: name } } : event)),
    ]);
    const line: Xml.Text = { _tag: 'Text', text: '\n' };
    const schemed = [...events.slice(0, start), ...restated, ...trail, ...events.slice(end), line].flatMap((event): readonly Xml.Event[] => (event._tag === 'Declaration' ? [event, line] : [event]));
    const planned = yield* selectEvents(events, 'TestAction', 'TestPlans', 'TestPlanReference');
    const located = Array.filterMap(planned, (reference) => Schema.decodeUnknownResult(TestPlanReference)(reference)).map(({ attributes }) => ({ at: join(base, attributes.reference[1]), primary: attributes.default === 'YES' }));
    const read = yield* Effect.forEach(located, ({ at }) => Schema.decodeEffect(Plan)(readJson<object>(tree, at)));
    const plans = Iterator.zip([located, read])
        .map(([{ at, primary }, { testTargets }]) => {
            const owned = testTargets.map((entry) => ({ entry, tested: Option.getOrUndefined(Schema.decodeUnknownOption(TestTarget)(entry))?.target }));
            return { at, primary, rows: owned.map(({ entry, tested }) => ({ entry, id: tested && join(base, tested.containerPath[1], tested.name) })) };
        })
        .toArray();
    const claimed = new Set(plans.flatMap(({ primary, rows }) => (primary ? [] : rows.map(Struct.get('id')))));
    const tests = declared.filter(({ type, id }) => type === 'test' && !claimed.has(id));
    const folders = new Set(packages.map(Struct.get('folder')));
    const updates = plans.filter(Struct.get('primary')).flatMap(({ at, rows }) => {
        const stated = new Map(rows.map(({ id, entry }) => [id, entry]));
        const foreign = rows.filter(({ id }) => id === undefined || !folders.has(dirname(id))).map(Struct.get('entry'));
        const next = [...tests.map(({ id, name, container }) => stated.get(id) ?? { target: { containerPath: container, identifier: name, name } }), ...foreign];
        return Equal.equals(next, rows.map(Struct.get('entry'))) ? [] : [{ at, next }];
    });
    const stale = !Equal.equals(listed.map(Struct.get('id')), members.map(Struct.get('id')));
    yield* stale ? Effect.map(Stream.fromIterable(schemed).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString), (next) => tree.write(file, next)) : Effect.void;
    updates.forEach(({ at, next }) => updateJson(tree, at, (raw: object) => ({ ...raw, testTargets: next })));
    return [...(stale ? [file] : []), ...updates.map(Struct.get('at'))];
});

const sync = Effect.fnUntraced(function* <E>(tree: Tree, dumped: (folder: string) => Effect.Effect<PackageDump, E>, file: string) {
    const base = join(file, '..', '..', '..', '..');
    const text = yield* Effect.fromNullishOr(tree.read(file, 'utf-8'));
    const events = yield* Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.runCollect);
    const entries = yield* selectEvents(events, 'BuildAction', 'BuildActionEntries', 'BuildActionEntry');
    const built = Schema.decodeUnknownOption(BuildableReferences)(yield* selectEvents(events, 'BuildAction', 'BuildActionEntries', 'BuildActionEntry', 'BuildableReference'));
    const members = Iterator.zip([entries, Option.getOrElse(built, Array.empty)])
        .map(
            ([
                entry,
                {
                    attributes: { BlueprintIdentifier: name, ReferencedContainer: container },
                },
            ]): SchemeMember => ({ entry, id: join(base, container[1], name), container: container.join(''), folder: join(base, container[1]) }),
        )
        .toArray();
    const isValid = members.length > 0 && members.length === entries.length && members.every(({ folder }) => tree.exists(join(folder, 'Package.swift')));
    return yield* isValid ? syncPackageScheme(tree, dumped, file, events, members) : Effect.succeed(Array.empty<string>());
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const schemes = Effect.fnUntraced(function* (tree: Tree) {
    const [files, cache] = yield* Effect.all(
        [
            Effect.tryPromise({
                try: () => globAsync(tree, ['**/*.{xcodeproj,xcworkspace}/xcshareddata/xcschemes/*.xcscheme']),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate shared Xcode schemes'),
            }),
            Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: dump(tree.root) }),
        ],
        { concurrency: 'unbounded' },
    );
    const written = yield* Effect.forEach(files.toSorted(), (file) => sync(tree, (folder) => Cache.get(cache, folder), file));
    return { outOfSyncMessage: 'Schemes or test plans list other targets than swift package dump-package', outOfSyncDetails: written.flat() } satisfies SyncGeneratorResult;
});

const generate = (tree: Tree) => runtime(schemes(tree));

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
