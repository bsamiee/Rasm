import { dirname, extname, join, relative } from 'node:path';
import { globAsync, readJson, readNxJson, type Tree, updateJson } from '@nx/devkit';
import type { SyncGeneratorResult } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cache, Cause, Effect, Equal, Option, Order, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { SwiftPackage } from '#/swift-package';

// --- [VALUES] --------------------------------------------------------------------------

const BUILD_FOR_ATTRIBUTES = ['buildForTesting', 'buildForRunning', 'buildForProfiling', 'buildForArchiving', 'buildForAnalyzing'] as const;
const TEST_ONLY_FLAGS = { ...Struct.Record(BUILD_FOR_ATTRIBUTES, 'NO'), buildForTesting: 'YES' } as const;
const SUITE_BUILT = { buildForTesting: 'NO' } as const;
const MODULE_FLAGS = { ...Struct.Record(BUILD_FOR_ATTRIBUTES, 'YES'), ...SUITE_BUILT } as const;

const line: Xml.Text = { _tag: 'Text', text: '\n' };

// --- [TYPES] ---------------------------------------------------------------------------

const ContainerPath = Schema.TemplateLiteralParser(['container:', Schema.String]);
const decodeBuildableReferences = Schema.decodeUnknownOption(Schema.Array(Schema.Struct({ attributes: Schema.Struct({ BlueprintIdentifier: Schema.String, ReferencedContainer: ContainerPath }) })));
const decodeTestPlanReference = Schema.decodeUnknownResult(Schema.Struct({ attributes: Schema.Struct({ reference: ContainerPath, default: Schema.optionalKey(Schema.String) }) }));
const decodePlan = Schema.decodeEffect(Schema.Struct({ testTargets: NxWorkspace.listOf(Schema.Record(Schema.String, Schema.Unknown)) }));
const decodeTestTarget = Schema.decodeUnknownOption(Schema.Struct({ target: Schema.Struct({ containerPath: ContainerPath, name: Schema.String }) }));
const decodeProject = Schema.decodeEffect(Schema.Struct({ packages: NxWorkspace.listOf(Schema.Struct({ path: Schema.optionalKey(Schema.String) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const selectEvents = (events: readonly Xml.Event[], ...path: readonly string[]) => Stream.fromIterable(events).pipe(Stream.pipeThroughChannel(Xml.elements(path)), Stream.runCollect);

const decodeEvents = (text: string) => Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.runCollect);
const withBuildForFlags = (entry: Xml.Element, flags: Record.ReadonlyRecord<string, string>): Xml.Element => ({ ...entry, attributes: { ...entry.attributes, ...flags } });

const serializeEvents = (list: readonly Xml.Event[]) => Stream.fromIterable(list).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString);

const sync = Effect.fnUntraced(function* <E>(tree: Tree, read: (folder: string) => Effect.Effect<SwiftPackage, E>, file: string) {
    const base = join(file, '..', '..', '..', '..');
    const text = yield* Effect.fromNullishOr(tree.read(file, 'utf-8'));
    const events = yield* decodeEvents(text);
    const entries = yield* selectEvents(events, 'Scheme', 'BuildAction', 'BuildActionEntries', 'BuildActionEntry');
    const references = decodeBuildableReferences(yield* selectEvents(events, 'Scheme', 'BuildAction', 'BuildActionEntries', 'BuildActionEntry', 'BuildableReference'));
    const members = Iterator.zip([entries, Option.getOrElse(references, Array.empty)])
        .map(([entry, { attributes }]) => ({ entry, id: join(base, attributes.ReferencedContainer[1], attributes.BlueprintIdentifier), container: attributes.ReferencedContainer.join(''), folder: join(base, attributes.ReferencedContainer[1]) }))
        .toArray();
    return yield* Array.isReadonlyArrayNonEmpty(members) && members.length === entries.length && members.every(({ folder }) => tree.exists(join(folder, 'Package.swift')))
        ? Effect.gen(function* () {
              const [head] = members;
              const packages = yield* Effect.forEach(Record.values(Array.groupBy(members, Struct.get('folder'))), ([first]) => Effect.map(read(first.folder), ({ products, targets }) => ({ ...first, products, targets })));
              const exportedIds = new Set(packages.flatMap(({ folder, products }) => products.flatMap(({ targets }) => targets.map((name) => join(folder, name)))));
              const packageTargets = packages.flatMap(({ container, folder, targets }) => targets.map(({ name, type, targetDependencies }) => ({ name, type, container, id: join(folder, name), deps: targetDependencies.map((dep) => join(folder, dep)) })));
              const dependentsById = Record.map(
                  Array.groupBy(
                      packageTargets.flatMap(({ id, deps }) => deps.map((dep) => ({ id, dep }))),
                      Struct.get('dep'),
                  ),
                  (rows) => new Set(rows.map(Struct.get('id'))),
              );
              const expandTestOnly = (current: ReadonlySet<string>): ReadonlySet<string> => {
                  const additions = packageTargets.filter(({ id, type }) => {
                      const parents = dependentsById[id];
                      return !current.has(id) && !exportedIds.has(id) && type === 'regular' && parents !== undefined && parents.size > 0 && [...parents].every((parent) => current.has(parent));
                  });
                  return additions.length === 0 ? current : expandTestOnly(new Set([...current, ...additions.map(Struct.get('id'))]));
              };
              const testOnlyIds = expandTestOnly(new Set(packageTargets.filter(({ type }) => type === 'test').map(Struct.get('id'))));
              const template = withBuildForFlags(members.find(({ id }) => !testOnlyIds.has(id))?.entry ?? withBuildForFlags(head.entry, MODULE_FLAGS), SUITE_BUILT);
              const templateFlags = Record.fromIterableWith(BUILD_FOR_ATTRIBUTES, (key) => [key, template.attributes[key] ?? 'YES'] as const);
              const entriesById = new Map(members.map(({ id, entry }) => [id, entry]));
              const buildTargets = packageTargets
                  .filter(({ type }) => type === 'regular' || type === 'executable')
                  .map(({ id, name, container }) => {
                      const existing = entriesById.get(id);
                      const entry = testOnlyIds.has(id)
                          ? withBuildForFlags(existing ?? template, TEST_ONLY_FLAGS)
                          : Option.fromUndefinedOr(existing).pipe(
                                Option.map((heldEntry) => (BUILD_FOR_ATTRIBUTES.every((key) => heldEntry.attributes[key] === TEST_ONLY_FLAGS[key]) ? withBuildForFlags(heldEntry, templateFlags) : withBuildForFlags(heldEntry, SUITE_BUILT))),
                                Option.getOrElse(() => template),
                            );
                      return { id, name, container, entry };
                  });
              const start = events.findIndex((event) => event._tag === 'StartElement' && event.name === 'BuildActionEntries') + 1;
              const end = events.findIndex((event) => event._tag === 'EndElement' && event.name === 'BuildActionEntries');
              const lead = events.slice(start, start + 1).filter(Predicate.isTagged('Text'));
              const trail = events.slice(end - 1, end).filter(Predicate.isTagged('Text'));
              const entryEvents = buildTargets.flatMap(({ name, container, entry }) => [
                  ...lead,
                  ...Xml.toEvents(entry).map((event) => (event._tag === 'StartElement' && event.name === 'BuildableReference' ? { ...event, attributes: { ...event.attributes, BlueprintIdentifier: name, BuildableName: name, BlueprintName: name, ReferencedContainer: container } } : event)),
              ]);
              const schemeEvents = [...events.slice(0, start), ...entryEvents, ...trail, ...events.slice(end), line].flatMap((event): readonly Xml.Event[] => (event._tag === 'Declaration' ? [event, line] : [event]));
              const planReferences = yield* selectEvents(events, 'Scheme', 'TestAction', 'TestPlans', 'TestPlanReference');
              const planLocations = Array.filterMap(planReferences, (reference) => decodeTestPlanReference(reference)).map(({ attributes }) => ({ planFile: join(base, attributes.reference[1]), primary: attributes.default === 'YES' }));
              const listings = yield* Effect.forEach(planLocations, ({ planFile }) => decodePlan(readJson<object>(tree, planFile)));
              const plans = Iterator.zip([planLocations, listings])
                  .map(([{ planFile, primary }, { testTargets }]) => ({
                      planFile,
                      primary,
                      rows: testTargets.map((entry) => ({
                          entry,
                          id: decodeTestTarget(entry).pipe(
                              Option.map(({ target }) => join(base, target.containerPath[1], target.name)),
                              Option.getOrUndefined,
                          ),
                      })),
                  }))
                  .toArray();
              const otherPlanTargets = new Set(plans.flatMap(({ primary, rows }) => (primary ? [] : rows.map(Struct.get('id')))));
              const tests = packageTargets.filter(({ type, id }) => type === 'test' && !otherPlanTargets.has(id));
              const folders = new Set(packages.map(Struct.get('folder')));
              const updates = plans.filter(Struct.get('primary')).flatMap(({ planFile, rows }) => {
                  const entriesByTarget = new Map(rows.map(({ id, entry }) => [id, entry]));
                  const foreign = rows.filter(({ id }) => id === undefined || !folders.has(dirname(id))).map(Struct.get('entry'));
                  const next = [...tests.map(({ id, name, container }) => entriesByTarget.get(id) ?? { target: { containerPath: container, identifier: name, name } }), ...foreign];
                  return Equal.equals(next, rows.map(Struct.get('entry'))) ? [] : [{ planFile, next }];
              });
              const stale = !Equal.equals(events.slice(start, end), [...entryEvents, ...trail]);
              yield* stale ? serializeEvents(schemeEvents).pipe(Effect.map((next) => tree.write(file, next))) : Effect.void;
              updates.forEach(({ planFile, next }) => updateJson(tree, planFile, (raw: object) => ({ ...raw, testTargets: next })));
              return { writtenFiles: [...(stale ? [file] : []), ...updates.map(Struct.get('planFile'))], folders: packages.map(Struct.get('folder')) };
          })
        : Effect.succeed({ writtenFiles: Array.empty<string>(), folders: Array.empty<string>() });
});

const syncWorkspace = Effect.fnUntraced(function* (tree: Tree, { workspace, folders, projects }: { readonly workspace: string; readonly folders: ReadonlySet<string>; readonly projects: readonly { readonly container: string; readonly folders: readonly string[] }[] }) {
    const file = join(workspace, 'contents.xcworkspacedata');
    const locations = [...folders, ...projects.filter((project) => project.folders.some((folder) => folders.has(folder))).map(Struct.get('container'))].map((path) => `group:${relative(dirname(workspace), path)}`);
    const currentLocations = yield* Option.match(Option.fromNullOr(tree.read(file, 'utf-8')), {
        onNone: () => Effect.succeed(Array.empty<string>()),
        onSome: (text) =>
            decodeEvents(text).pipe(
                Effect.flatMap((events) => selectEvents(events, 'Workspace', 'FileRef')),
                Effect.map(Array.map(({ attributes }) => attributes['location'] ?? '')),
            ),
    });
    const document: Xml.Element = { name: 'Workspace', attributes: { version: '1.0' }, children: [...locations.flatMap((location) => ['\n    ', { name: 'FileRef', attributes: { location }, children: [] }]), '\n'] };
    const stale = !Equal.equals(currentLocations, locations);
    yield* stale ? serializeEvents([{ _tag: 'Declaration', version: '1.0' }, line, ...Xml.toEvents(document), line]).pipe(Effect.map((next) => tree.write(file, next))) : Effect.void;
    return stale ? [file] : [];
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const writePackageSchemes = (tree: Tree) =>
    NxRuntime(
        Effect.gen(function* () {
            const matches = yield* Effect.tryPromise({
                try: () => globAsync(tree, ['**/*.{xcodeproj,xcworkspace}/xcshareddata/xcschemes/*.xcscheme', '**/*.xcodeproj/project.xcproj', '**/Package.swift']),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate shared Xcode schemes, Xcode projects, and Swift packages'),
            });
            const { '.swift': manifests = [], '.xcproj': projectFiles = [], '.xcscheme': files = [] } = Array.groupBy(matches, extname);
            const reader = yield* SwiftPackage.open({ workspaceRoot: tree.root, cacheRoot: NxWorkspace.cacheRoot(tree.root, readNxJson(tree) ?? {}), answers: (spec) => Plugin.answers(tree.root, spec) }, manifests);
            const cache = yield* Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: (folder: string) => reader.read(join(folder, 'Package.swift')) });
            const schemeResults = yield* Effect.forEach(files.toSorted(Order.String), (file) =>
                Effect.map(
                    sync(tree, (folder) => Cache.get(cache, folder), file),
                    (result) => ({ ...result, workspace: join(file, '..', '..', '..') }),
                ),
            );
            const projects = yield* Effect.forEach(projectFiles.toSorted(Order.String), (projectFile) =>
                Effect.map(decodeProject(readJson<object>(tree, projectFile)), ({ packages }) => ({ container: dirname(projectFile), folders: packages.flatMap(({ path }) => Array.fromNullishOr(path).map((packagePath) => join(dirname(dirname(projectFile)), packagePath))) })),
            );
            const workspaceFiles = yield* Effect.forEach(
                Record.toEntries(
                    Array.groupBy(
                        schemeResults.filter(({ workspace, folders }) => extname(workspace) === '.xcworkspace' && folders.length > 0),
                        Struct.get('workspace'),
                    ),
                ),
                ([workspace, rows]) => syncWorkspace(tree, { workspace, folders: new Set(rows.flatMap(Struct.get('folders'))), projects }),
            );
            return { outOfSyncMessage: 'Schemes, test plans, or workspace file references list other members than swift package dump-package and the Xcode projects using each package', outOfSyncDetails: [...schemeResults.flatMap(Struct.get('writtenFiles')), ...workspaceFiles.flat()] } satisfies SyncGeneratorResult;
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { writePackageSchemes };
