import { dirname, extname, join, relative } from 'node:path';
import { globAsync, readJson, type Tree, updateJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { Runtime } from '@rasm/nx/runtime';
import { Array, Cache, Cause, Effect, Equal, Option, Order, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { SwiftPackage } from '#/swift-package';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILD_FOR_ATTRIBUTES = ['buildForTesting', 'buildForRunning', 'buildForProfiling', 'buildForArchiving', 'buildForAnalyzing'] as const;
const TEST_ONLY_FLAGS = { buildForTesting: 'YES', buildForRunning: 'NO', buildForProfiling: 'NO', buildForArchiving: 'NO', buildForAnalyzing: 'NO' } as const;
const ALL_YES_FLAGS = { buildForTesting: 'YES', buildForRunning: 'YES', buildForProfiling: 'YES', buildForArchiving: 'YES', buildForAnalyzing: 'YES' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ContainerPath = Schema.TemplateLiteralParser(['container:', Schema.String]);
const TargetDependencyTuple = Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.Unknown]), [Schema.Unknown]);
const TargetDependency = Schema.Struct({ byName: Schema.optionalKey(TargetDependencyTuple), target: Schema.optionalKey(TargetDependencyTuple) });
class PackageDump extends Schema.Opaque<PackageDump>()(
    Schema.Struct({
        products: Schema.Array(Schema.Struct({ targets: Schema.Array(Schema.String) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        targets: Schema.Array(Schema.Struct({ name: Schema.String, type: Schema.String, dependencies: Schema.Array(TargetDependency).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) })),
    }),
) {}
const decodePackageDump = Schema.decodeEffect(Schema.fromJsonString(PackageDump));
const decodeBuildableReferences = Schema.decodeUnknownOption(Schema.Array(Schema.Struct({ attributes: Schema.Struct({ BlueprintIdentifier: Schema.String, ReferencedContainer: ContainerPath }) })));
const decodeTestPlanReference = Schema.decodeUnknownResult(Schema.Struct({ attributes: Schema.Struct({ reference: ContainerPath, default: Schema.optionalKey(Schema.String) }) }));
const decodePlan = Schema.decodeEffect(Schema.Struct({ testTargets: Schema.Array(Schema.Record(Schema.String, Schema.Unknown)).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }));
const decodeTestTarget = Schema.decodeUnknownOption(Schema.Struct({ target: Schema.Struct({ containerPath: ContainerPath, name: Schema.String }), selectedTags: Schema.optionalKey(Schema.Struct({ tags: Schema.Array(Schema.String) })) }));
const decodeProject = Schema.decodeEffect(Schema.Struct({ packages: Schema.Array(Schema.Struct({ path: Schema.optionalKey(Schema.String) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }));
const decodeFileRefs = Schema.decodeUnknownEffect(Schema.Array(Schema.Struct({ attributes: Schema.Struct({ location: Schema.String }) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const selectEvents = (events: readonly Xml.Event[], ...path: readonly string[]) => Stream.fromIterable(events).pipe(Stream.pipeThroughChannel(Xml.elements(path)), Stream.runCollect);

const decodeEvents = (text: string) => Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.runCollect);

const line: Xml.Text = { _tag: 'Text', text: '\n' };

const withBuildForFlags = (entry: Xml.Element, flags: Record.ReadonlyRecord<string, string>): Xml.Element => ({ ...entry, attributes: { ...entry.attributes, ...flags } });

const serializeEvents = (list: readonly Xml.Event[]) => Stream.fromIterable(list).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString);

const sync = Effect.fnUntraced(function* <E>(tree: Tree, dumped: (folder: string) => Effect.Effect<PackageDump, E>, file: string) {
    const base = join(file, '..', '..', '..', '..');
    const text = yield* Effect.fromNullishOr(tree.read(file, 'utf-8'));
    const events = yield* decodeEvents(text);
    const entries = yield* selectEvents(events, 'Scheme', 'BuildAction', 'BuildActionEntries', 'BuildActionEntry');
    const built = decodeBuildableReferences(yield* selectEvents(events, 'Scheme', 'BuildAction', 'BuildActionEntries', 'BuildActionEntry', 'BuildableReference'));
    const members = Iterator.zip([entries, Option.getOrElse(built, Array.empty)])
        .map(([entry, { attributes }]) => ({ entry, id: join(base, attributes.ReferencedContainer[1], attributes.BlueprintIdentifier), container: attributes.ReferencedContainer.join(''), folder: join(base, attributes.ReferencedContainer[1]) }))
        .toArray();
    return yield* Array.isReadonlyArrayNonEmpty(members) && members.length === entries.length && members.every(({ folder }) => tree.exists(join(folder, 'Package.swift')))
        ? Effect.gen(function* () {
              const [head] = members;
              const packages = yield* Effect.forEach(Record.values(Array.groupBy(members, Struct.get('folder'))), ([first]) => Effect.map(dumped(first.folder), ({ products, targets }) => ({ ...first, products, targets })));
              const exportedIds = new Set(packages.flatMap(({ folder, products }) => products.flatMap(({ targets }) => targets.map((name) => join(folder, name)))));
              const declared = packages.flatMap(({ container, folder, targets }) => targets.map(({ name, type, dependencies }) => ({ name, type, container, id: join(folder, name), deps: dependencies.flatMap(({ byName, target }) => Array.fromNullishOr(byName?.[0] ?? target?.[0]).map((dep) => join(folder, dep))) })));
              const dependentsById = Record.map(
                  Array.groupBy(
                      declared.flatMap(({ id, deps }) => deps.map((dep) => ({ id, dep }))),
                      Struct.get('dep'),
                  ),
                  (rows) => new Set(rows.map(Struct.get('id'))),
              );
              const expandTestOnly = (current: ReadonlySet<string>): ReadonlySet<string> => {
                  const added = declared.filter(({ id, type }) => {
                      const parents = dependentsById[id];
                      return !current.has(id) && !exportedIds.has(id) && type === 'regular' && parents !== undefined && parents.size > 0 && [...parents].every((parent) => current.has(parent));
                  });
                  return added.length === 0 ? current : expandTestOnly(new Set([...current, ...added.map(Struct.get('id'))]));
              };
              const testOnlyIds = expandTestOnly(new Set(declared.filter(({ type }) => type === 'test').map(Struct.get('id'))));
              const template = members.find(({ id }) => !testOnlyIds.has(id))?.entry ?? withBuildForFlags(head.entry, ALL_YES_FLAGS);
              const templateFlags = Record.fromIterableWith(BUILD_FOR_ATTRIBUTES, (key) => [key, template.attributes[key] ?? 'YES'] as const);
              const held = new Map(members.map(({ id, entry }) => [id, entry]));
              const listed = declared
                  .filter(({ type }) => type === 'regular' || type === 'executable')
                  .map(({ id, name, container }) => {
                      const existing = held.get(id);
                      const entry = testOnlyIds.has(id)
                          ? withBuildForFlags(existing ?? template, TEST_ONLY_FLAGS)
                          : Option.fromUndefinedOr(existing).pipe(
                                Option.map((heldEntry) => (BUILD_FOR_ATTRIBUTES.every((key) => heldEntry.attributes[key] === TEST_ONLY_FLAGS[key]) ? withBuildForFlags(heldEntry, templateFlags) : heldEntry)),
                                Option.getOrElse(() => template),
                            );
                      return { id, name, container, entry };
                  });
              const start = events.findIndex((event) => event._tag === 'StartElement' && event.name === 'BuildActionEntries') + 1;
              const end = events.findIndex((event) => event._tag === 'EndElement' && event.name === 'BuildActionEntries');
              const lead = events.slice(start, start + 1).filter(Predicate.isTagged('Text'));
              const trail = events.slice(end - 1, end).filter(Predicate.isTagged('Text'));
              const restated = listed.flatMap(({ name, container, entry }) => [
                  ...lead,
                  ...Xml.toEvents(entry).map((event) => (event._tag === 'StartElement' && event.name === 'BuildableReference' ? { ...event, attributes: { ...event.attributes, BlueprintIdentifier: name, BuildableName: name, BlueprintName: name, ReferencedContainer: container } } : event)),
              ]);
              const schemed = [...events.slice(0, start), ...restated, ...trail, ...events.slice(end), line].flatMap((event): readonly Xml.Event[] => (event._tag === 'Declaration' ? [event, line] : [event]));
              const planned = yield* selectEvents(events, 'Scheme', 'TestAction', 'TestPlans', 'TestPlanReference');
              const located = Array.filterMap(planned, (reference) => decodeTestPlanReference(reference)).map(({ attributes }) => ({ at: join(base, attributes.reference[1]), primary: attributes.default === 'YES' }));
              const read = yield* Effect.forEach(located, ({ at }) => decodePlan(readJson<object>(tree, at)));
              const plans = Iterator.zip([located, read])
                  .map(([{ at, primary }, { testTargets }]) => {
                      const owned = testTargets.map((entry) => ({ entry, tested: Option.getOrUndefined(decodeTestTarget(entry)) }));
                      return { at, primary, rows: owned.map(({ entry, tested }) => ({ entry, id: tested && join(base, tested.target.containerPath[1], tested.target.name), selected: tested?.selectedTags?.tags ?? [] })) };
                  })
                  .toArray();
              const complementary = plans.flatMap(({ primary, rows }) => (primary ? [] : rows));
              const claimed = new Set(complementary.filter(({ selected }) => selected.length === 0).map(Struct.get('id')));
              const skipped = Record.map(
                  Array.groupBy(
                      complementary.flatMap(({ id, selected }) => (id === undefined || selected.length === 0 ? [] : [{ id, selected }])),
                      Struct.get('id'),
                  ),
                  (rows) => Array.sort(Array.dedupe(rows.flatMap(Struct.get('selected'))), Order.String),
              );
              const tests = declared.filter(({ type, id }) => type === 'test' && !claimed.has(id));
              const folders = new Set(packages.map(Struct.get('folder')));
              const updates = plans.filter(Struct.get('primary')).flatMap(({ at, rows }) => {
                  const stated = new Map(rows.map(({ id, entry }) => [id, entry]));
                  const foreign = rows.filter(({ id }) => id === undefined || !folders.has(dirname(id))).map(Struct.get('entry'));
                  const next = [
                      ...tests.map(({ id, name, container }) => {
                          const kept = Record.remove(stated.get(id) ?? { target: { containerPath: container, identifier: name, name } }, 'skippedTags');
                          const shaped = Option.match(Record.get(skipped, id), { onNone: () => kept, onSome: (tags) => ({ ...kept, skippedTags: { tags } }) });
                          return Record.fromEntries(
                              Array.sort(
                                  Record.toEntries(shaped),
                                  Order.mapInput(Order.String, ([key]: readonly [string, unknown]) => key),
                              ),
                          );
                      }),
                      ...foreign,
                  ];
                  return Equal.equals(next, rows.map(Struct.get('entry'))) ? [] : [{ at, next }];
              });
              const open = events.at(start - 1);
              const close = events.at(end);
              const [currentEntriesXml, nextEntriesXml] = yield* open !== undefined && close !== undefined ? Effect.all([serializeEvents(events.slice(start - 1, end + 1)), serializeEvents([open, ...restated, ...trail, close])], { concurrency: 'unbounded' }) : Effect.succeed(['', 'next'] as const);
              const stale = currentEntriesXml !== nextEntriesXml;
              yield* stale ? serializeEvents(schemed).pipe(Effect.map((next) => tree.write(file, next))) : Effect.void;
              updates.forEach(({ at, next }) => updateJson(tree, at, (raw: object) => ({ ...raw, testTargets: next })));
              return { written: [...(stale ? [file] : []), ...updates.map(Struct.get('at'))], folders: packages.map(Struct.get('folder')) };
          })
        : Effect.succeed({ written: Array.empty<string>(), folders: Array.empty<string>() });
});

const link = Effect.fnUntraced(function* (tree: Tree, { workspace, folders, projects }: { readonly workspace: string; readonly folders: ReadonlySet<string>; readonly projects: readonly { readonly at: string; readonly folders: readonly string[] }[] }) {
    const file = join(workspace, 'contents.xcworkspacedata');
    const locations = [...folders, ...projects.filter((project) => project.folders.some((folder) => folders.has(folder))).map(Struct.get('at'))].map((at) => `group:${relative(dirname(workspace), at)}`);
    const held = yield* Option.match(Option.fromNullOr(tree.read(file, 'utf-8')), {
        onNone: () => Effect.succeed(Array.empty<string>()),
        onSome: (text) =>
            decodeEvents(text).pipe(
                Effect.flatMap((events) => selectEvents(events, 'Workspace', 'FileRef')),
                Effect.flatMap(decodeFileRefs),
                Effect.map(Array.map(({ attributes }) => attributes.location)),
            ),
    });
    const document: Xml.Element = { name: 'Workspace', attributes: { version: '1.0' }, children: [...locations.flatMap((location) => ['\n    ', { name: 'FileRef', attributes: { location }, children: [] }]), '\n'] };
    const stale = !Equal.equals(held, locations);
    yield* stale ? serializeEvents([{ _tag: 'Declaration', version: '1.0' }, line, ...Xml.toEvents(document), line]).pipe(Effect.map((next) => tree.write(file, next))) : Effect.void;
    return stale ? [file] : [];
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const generate = (tree: Tree) =>
    Runtime(
        Effect.gen(function* () {
            const found = yield* Effect.tryPromise({
                try: () => globAsync(tree, ['**/*.{xcodeproj,xcworkspace}/xcshareddata/xcschemes/*.xcscheme', '**/*.xcodeproj/project.xcproj', '**/Package.swift']),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate shared Xcode schemes, Xcode projects, and Swift packages'),
            });
            const { '.swift': manifests = [], '.xcproj': projectFiles = [], '.xcscheme': files = [] } = Array.groupBy(found, extname);
            const reader = yield* SwiftPackage.open({ workspaceRoot: tree.root, manifests, cacheRoot: yield* SwiftPackage.cacheRoot });
            const cache = yield* Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: (folder: string) => Effect.flatMap(reader.dump(join(folder, 'Package.swift')), decodePackageDump) });
            const synced = yield* Effect.forEach(files.toSorted(Order.String), (file) =>
                Effect.map(
                    sync(tree, (folder) => Cache.get(cache, folder), file),
                    (result) => ({ ...result, workspace: join(file, '..', '..', '..') }),
                ),
            );
            const projects = yield* Effect.forEach(projectFiles.toSorted(Order.String), (at) => Effect.map(decodeProject(readJson<object>(tree, at)), ({ packages }) => ({ at: dirname(at), folders: packages.flatMap(({ path }) => Array.fromNullishOr(path).map((held) => join(dirname(dirname(at)), held))) })));
            const linked = yield* Effect.forEach(
                Record.toEntries(
                    Array.groupBy(
                        synced.filter(({ workspace, folders }) => extname(workspace) === '.xcworkspace' && folders.length > 0),
                        Struct.get('workspace'),
                    ),
                ),
                ([workspace, rows]) => link(tree, { workspace, folders: new Set(rows.flatMap(Struct.get('folders'))), projects }),
            );
            return { outOfSyncMessage: 'Schemes, test plans, or workspace file references list other members than swift package dump-package and the Xcode projects using each package', outOfSyncDetails: [...synced.flatMap(Struct.get('written')), ...linked.flat()] } satisfies SyncGeneratorResult;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { generate };
