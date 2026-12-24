import { basename, extname, isAbsolute, posix, resolve } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Xcconfig } from '@rasm/nx/xcconfig';
import { Array, Cache, Cause, Effect, FileSystem, Function, Glob, Match, Option, Predicate, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Json5, Xml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const VERSION_PATH = ['build-settings', 'MARKETING_VERSION'] as const;
const SCRIPT_PATH = /\$(?:\((?:PROJECT_DIR|SOURCE_ROOT|SRCROOT)\)|\{(?:PROJECT_DIR|SOURCE_ROOT|SRCROOT)\}|PROJECT_DIR|SOURCE_ROOT|SRCROOT)\/(?<path>[^\s"$&';<>\\`\|]+)/gv;
const RESOLVED_SETTINGS = ['INFOPLIST_FILE', 'CODE_SIGN_ENTITLEMENTS'] as const;
const APPLICATION_TYPES = new Set(['application', 'com.apple.product-type.application']);
const VIRTUAL_PREFIXES = ['<PRODUCTS>/', '<DEVELOPER>/', '<SDK>/', '<SOURCE_ROOT>/'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface FileNodeEncoded {
    readonly kind?: string;
    readonly name?: string;
    readonly path?: string;
    readonly id?: string;
    readonly 'target-membership'?: readonly unknown[];
    readonly children?: readonly FileNodeEncoded[];
}

interface Reference {
    readonly owner: string;
    readonly setting: string;
    readonly path?: string | undefined;
}

interface XcconfigSource {
    readonly reference: Reference;
    readonly assignments: ReturnType<typeof Xcconfig.assignments>;
}

interface BuiltProject {
    readonly configuration: string;
    readonly products: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string | undefined>>;
}

const Paths = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const PhaseInputs = Schema.Struct({ files: Paths, lists: Paths, script: Schema.optionalKey(Schema.String) }).pipe(Schema.encodeKeys({ files: 'input-paths', lists: 'input-file-list-paths' }));
const RuleInputs = Schema.Struct({ files: Paths, lists: Paths, script: Schema.optionalKey(Schema.String) }).pipe(Schema.encodeKeys({ files: 'input-files', lists: 'input-file-lists' }));
const BuildSettingsMap = Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Array(Schema.String)]));
const GroupTreeRef = Schema.Union([Schema.String, Schema.Struct({ anchor: Schema.String, 'relative-path': Schema.optionalKey(Schema.String) })]);
const ConfigurationEntry = Schema.Union([Schema.String, Schema.Struct({ name: Schema.NonEmptyString, file: Schema.optionalKey(GroupTreeRef) })]);
const FileNode: Schema.Codec<FileNodeEncoded, FileNodeEncoded> = Schema.Struct({
    ...Struct.Record(['kind', 'name', 'path', 'id'] as const, Schema.optionalKey(Schema.String)),
    'target-membership': Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
    children: Schema.suspend(() => FileNode).pipe(Schema.Array, Schema.optionalKey),
});
const TargetEntry = Schema.Struct({
    name: Schema.NonEmptyString,
    id: Schema.NonEmptyString,
    'product-type': Schema.optionalKey(Schema.String),
    configurations: ConfigurationEntry.pipe(Schema.Array, Schema.optionalKey),
    'specialized-configurations': ConfigurationEntry.pipe(Schema.Array, Schema.optionalKey),
    'build-settings': BuildSettingsMap.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    'build-phases': Schema.Array(Schema.Union([Schema.String, PhaseInputs])).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    'build-rules': Schema.Array(RuleInputs).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    'package-product-members': Schema.Array(Schema.Struct({ package: Schema.optionalKey(Schema.String), 'product-name': Schema.NonEmptyString })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    dependencies: Schema.Array(Schema.Union([Schema.String, Schema.Struct({ project: Schema.optionalKey(GroupTreeRef), package: Schema.optionalKey(Schema.String), 'product-name': Schema.optionalKey(Schema.NonEmptyString) })])).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
});
const ProjectFile = Schema.Struct({
    'default-configuration': Schema.NonEmptyString,
    configurations: Schema.Array(ConfigurationEntry),
    packages: Schema.Array(Schema.Struct({ kind: Schema.String, path: Schema.optionalKey(Schema.String) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    files: Schema.Array(FileNode).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    'imported-products': Schema.Array(Schema.Struct({ project: GroupTreeRef })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    targets: Schema.Array(TargetEntry).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    'build-settings': BuildSettingsMap.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});
const decodeProjectFile = Schema.decodeUnknownEffect(ProjectFile);
const PlanOptions = Schema.Struct({ codeCoverage: Schema.optionalKey(Schema.Boolean) });
const decodeTestPlan = Schema.decodeUnknownEffect(
    Schema.Struct({
        defaultOptions: PlanOptions.pipe(Schema.optionalKey),
        configurations: Schema.Array(Schema.Struct({ options: PlanOptions.pipe(Schema.optionalKey) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        testTargets: Schema.Array(Schema.Struct({ target: Schema.Struct({ containerPath: Schema.String, identifier: Schema.String }), enabled: Schema.optionalKey(Schema.Boolean) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

const formatError = (error: unknown): string => (Error.isError(error) ? error.message : globalThis.String(error));
const failWith = (origin: string, verb: string) => (error: unknown) => new Cause.UnknownError(error, `${origin} ${verb} ${formatError(error)}`);
const decodeJson5 = <A, E, R>(file: string, text: string, decode: (value: unknown) => Effect.Effect<A, E, R>) => Json5.parse(text).pipe(Effect.fromResult, Effect.flatMap(decode), Effect.mapError(failWith(file, 'undecodable')));
const parseXml = (file: string, text: string) => Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.runCollect, Effect.mapError(failWith(file, 'undecodable')));
const selectXml = (events: readonly Xml.Event[], ...path: readonly string[]) => Stream.fromIterable(events).pipe(Stream.pipeThroughChannel(Xml.elements(path)), Stream.runCollect);

const readPlistString = Effect.fnUntraced(function* (file: string, text: string, key: string) {
    const dict = yield* parseXml(file, text).pipe(
        Effect.flatMap((events) => selectXml(events, 'plist', 'dict').pipe(Effect.mapError(failWith(file, 'undecodable')))),
        Effect.flatMap((dicts) => Array.head(dicts).pipe(Effect.fromOption(() => new Cause.UnknownError(file, `${file} undecodable missing plist dict`)))),
    );
    const elements = dict.children.filter((child): child is Xml.Element => !Predicate.isString(child));
    const found = elements.findIndex((el, i) => i % 2 === 0 && el.name === 'key' && el.children.filter(Predicate.isString).join('').trim() === key);
    const value = found === -1 ? undefined : elements[found + 1];
    return value?.name === 'string' ? value.children.filter(Predicate.isString).join('') : undefined;
});

// --- [CONTAINERS]

const stemOf = (path: string) => basename(path, extname(path));

const parseSchemes = Effect.fnUntraced(function* (workspaceRoot: string, container: string, built: ReadonlyMap<string, BuiltProject>) {
    const fs = yield* FileSystem.FileSystem;
    const sharedDir = Xcconfig.locate(container, 'xcshareddata/xcschemes');
    const entries = (yield* NxWorkspace.list(resolve(workspaceRoot, sharedDir))).filter((entry) => extname(entry) === '.xcscheme').toSorted();
    const root = posix.dirname(container);
    const place = (ref: string) => Xcconfig.locate(root, ref.startsWith('container:') ? ref.slice('container:'.length) : ref);
    const childBuildables = (parent: Xml.Element) =>
        parent.children.filter((child): child is Xml.Element => !Predicate.isString(child) && child.name === 'BuildableReference').flatMap(({ attributes: { ReferencedContainer: ref, BlueprintIdentifier: target } }) => (ref !== undefined && target !== undefined ? [{ container: place(ref), target }] : []));

    return yield* Effect.forEach(
        entries,
        Effect.fnUntraced(function* (entry) {
            const file = Xcconfig.locate(sharedDir, entry);
            const events = yield* fs.readFileString(resolve(workspaceRoot, file)).pipe(
                Effect.mapError(failWith(file, 'unreadable')),
                Effect.flatMap((text) => parseXml(file, text)),
            );
            const [buildEntries, planRefs, testableRefs, launchActions, archiveActions, testActions, analyzeActions] = yield* Effect.all([
                selectXml(events, 'Scheme', 'BuildAction', 'BuildActionEntries', 'BuildActionEntry'),
                selectXml(events, 'Scheme', 'TestAction', 'TestPlans', 'TestPlanReference'),
                selectXml(events, 'Scheme', 'TestAction', 'Testables', 'TestableReference'),
                selectXml(events, 'Scheme', 'LaunchAction'),
                selectXml(events, 'Scheme', 'ArchiveAction'),
                selectXml(events, 'Scheme', 'TestAction'),
                selectXml(events, 'Scheme', 'AnalyzeAction'),
            ]).pipe(Effect.mapError(failWith(file, 'undecodable')));
            const buildables = buildEntries.flatMap(childBuildables);
            const selected = (flag: string) => buildEntries.filter(({ attributes }) => attributes[flag] === 'YES').flatMap(childBuildables);
            const plans = planRefs.flatMap(({ attributes }) => (attributes['reference'] === undefined ? [] : [{ path: place(attributes['reference']), default: attributes['default'] === 'YES' }]));
            const testables = testableRefs.filter(({ attributes }) => attributes['skipped'] !== 'YES').flatMap(childBuildables);
            const plannedTests = yield* Effect.forEach(plans, ({ path }) =>
                NxWorkspace.read(resolve(workspaceRoot, path)).pipe(
                    Effect.mapError(failWith(path, 'unreadable')),
                    Effect.flatMap(
                        Option.match({
                            onNone: () => Effect.succeed({ codeCoverage: false, entries: Array.empty<{ readonly container: string; readonly target: string }>() }),
                            onSome: (raw) =>
                                decodeJson5(path, raw, decodeTestPlan).pipe(
                                    Effect.map(({ defaultOptions, configurations, testTargets }) => ({
                                        codeCoverage: defaultOptions?.codeCoverage === true || configurations.some(({ options }) => options?.codeCoverage === true),
                                        entries: testTargets.filter(({ enabled }) => enabled !== false).map(({ target }) => ({ container: place(target.containerPath), target: target.identifier })),
                                    })),
                                ),
                        }),
                    ),
                ),
            );
            const launch = launchActions[0]?.attributes['buildConfiguration'];
            const archiving = selected('buildForArchiving');
            const archived = archiving.flatMap((item) => Array.fromNullishOr(built.get(item.container)).map((project) => ({ target: item.target, project })));
            const configuration = archiveActions[0]?.attributes['buildConfiguration'] ?? archived[0]?.project.configuration;
            const archive = UndefinedOr.map(configuration, (chosen) => {
                const matching = archived.filter(({ target, project }) => chosen in (project.products[target] ?? {}));
                const feed = matching.map(({ target, project }) => project.products[target]?.[chosen]).find(Predicate.isString);
                return matching.length === 0 ? undefined : { configuration: chosen, ...(feed !== undefined && { feed }) };
            });
            const name = stemOf(file);
            const missingTargets = buildables.flatMap((item): readonly Reference[] => (built.has(item.container) && !(item.target in (built.get(item.container)?.products ?? {})) ? [{ owner: `scheme ${name}`, setting: `BlueprintIdentifier ${item.target} in ${item.container}`, path: undefined }] : []));
            return {
                scheme: {
                    name,
                    file,
                    containers: buildables.map(Struct.get('container')),
                    actions: { build: selected('buildForRunning'), analyze: selected('buildForAnalyzing'), test: [...selected('buildForTesting'), ...testables, ...plannedTests.flatMap(Struct.get('entries'))], archive: archiving },
                    testBuilds: selected('buildForTesting'),
                    planFiles: Record.fromEntries(plans.map(({ path }) => [stemOf(path), path] as const)),
                    plans: Array.zipWith(plans, plannedTests, ({ path, default: isDefault }, { codeCoverage, entries: planEntries }) => ({ name: stemOf(path), default: isDefault, entries: planEntries, ...(codeCoverage && { codeCoverage }) })),
                    testables,
                    tests: plans.length > 0 || testables.length > 0,
                    configurations: Record.map({ build: launchActions, test: testActions, analyze: analyzeActions }, ([action]) => action?.attributes['buildConfiguration'] ?? 'Debug'),
                    ...(launch !== undefined && { launch }),
                    ...(archive !== undefined && { archive }),
                },
                references: [...plans.map(({ path }): Reference => ({ owner: `scheme ${name}`, setting: 'TestPlanReference', path })), ...missingTargets],
            };
        }),
    );
});

const WORKSPACE_LOCATIONS: Record.ReadonlyRecord<string, (groupDir: string, root: string, rawPath: string) => string> = { group: (groupDir, _, rawPath) => Xcconfig.locate(groupDir, rawPath), container: (_, root, rawPath) => Xcconfig.locate(root, rawPath), absolute: (_, __, rawPath) => posix.normalize(rawPath) };

const workspaceMembers = (element: Xml.Element, groupDir: string, root: string): readonly string[] =>
    element.children
        .filter((child): child is Xml.Element => !Predicate.isString(child))
        .flatMap((child) => {
            const loc = child.attributes['location'] ?? 'group:';
            const colon = loc.indexOf(':');
            const [kind, rawPath] = colon === -1 ? ['group', loc] : [loc.slice(0, colon), loc.slice(colon + 1)];
            const place = WORKSPACE_LOCATIONS[kind]?.(groupDir, root, rawPath);
            const handlers: Record.ReadonlyRecord<string, (at: string) => readonly string[]> = { Group: (at) => workspaceMembers(child, at, root), FileRef: Array.of };
            return place === undefined ? [] : (handlers[child.name]?.(place) ?? []);
        });

const checkReferences = Effect.fnUntraced(function* <C extends { readonly path: string }>(workspaceRoot: string, container: C, references: readonly Reference[]) {
    const fs = yield* FileSystem.FileSystem;
    const missing = yield* Effect.filter(references, ({ path }) => (path === undefined ? Effect.succeed(true) : Effect.map(fs.exists(resolve(workspaceRoot, path)), (present) => !present)));
    const unique = Array.dedupe(missing.map(({ owner, setting, path }) => (path === undefined ? `${owner} ${setting} resolves to nothing` : `${owner} ${setting}: ${path}`))).toSorted();
    return unique.length === 0 ? container : yield* new Cause.UnknownError(container.path, `${container.path} missing ${unique.join(', ')}`);
});

const analyzeProject = Effect.fnUntraced(function* (workspaceRoot: string, container: string) {
    const fs = yield* FileSystem.FileSystem;
    const file = Xcconfig.locate(container, 'project.xcproj');
    const decoded = yield* fs.readFileString(resolve(workspaceRoot, file)).pipe(
        Effect.mapError(failWith(file, 'unreadable')),
        Effect.flatMap((text) => decodeJson5(container, text, decodeProjectFile)),
    );
    const root = posix.dirname(container);
    const flatten = (items: readonly FileNodeEncoded[], groupDir: string | undefined, prefix: readonly string[]): readonly { readonly names: string; readonly id?: string | undefined; readonly path?: string | undefined; readonly built: boolean }[] =>
        items.flatMap((node) => {
            const raw = node.path;
            const location = Match.value(raw).pipe(
                Match.when(Predicate.isUndefined, () => groupDir),
                Match.when(String.startsWith('<PROJECT>/'), (p) => Xcconfig.locate(root, p.slice('<PROJECT>/'.length))),
                Match.when((p) => VIRTUAL_PREFIXES.some((tag) => p.startsWith(tag)), Function.constUndefined),
                Match.when(isAbsolute, posix.normalize),
                Match.orElse((p) => UndefinedOr.map(groupDir, (dir) => Xcconfig.locate(dir, p))),
            );
            const stripped = raw === undefined ? '' : raw.replace(/^<[A-Z_]+>\//v, '');
            const nextNames = [...prefix, node.name ?? (stripped === '' ? '' : posix.basename(stripped))];
            return [{ names: nextNames.join('/'), id: node.id, path: location, built: node.kind !== 'group' && (node['target-membership']?.length ?? 0) > 0 }, ...flatten(node.children ?? [], location, nextNames)];
        });
    const flat = flatten(decoded.files, root, []);
    const byId = new Map(flat.toReversed().flatMap(({ id, path }) => (id === undefined ? [] : [[id, path] as const])));
    const byName = new Map(flat.toReversed().map(({ names, path }) => [names, path] as const));
    const lookup = (ref: string) => (byId.has(ref) ? byId.get(ref) : byName.get(ref));
    const builtFiles = Array.dedupe(flat.filter(Struct.get('built')).flatMap(({ path }) => Array.fromNullishOr(path))).toSorted();
    const pathOf = (ref: typeof GroupTreeRef.Type) => (Predicate.isString(ref) ? lookup(ref) : UndefinedOr.map(lookup(ref.anchor), (base) => (ref['relative-path'] === undefined ? base : Xcconfig.locate(base, ref['relative-path']))));
    const locals = decoded.packages.flatMap((pkg) => (pkg.kind === 'local' && pkg.path !== undefined ? [{ rawIdentity: posix.basename(pkg.path).toLowerCase(), resolvedIdentity: basename(resolve(workspaceRoot, Xcconfig.locate(root, pkg.path))).toLowerCase(), path: Xcconfig.locate(root, pkg.path) }] : []));
    const linkedByPackage = Array.groupBy(
        decoded.targets.flatMap((t) => [...t['package-product-members'], ...t.dependencies.flatMap((dep) => (!Predicate.isString(dep) && dep['product-name'] !== undefined ? [{ package: dep.package, 'product-name': dep['product-name'] }] : []))]),
        ({ package: pkg }) => (pkg ?? '').toLowerCase(),
    );
    const configurations = decoded.configurations.map((entry) => (Predicate.isString(entry) ? entry : entry.name));
    const loadBaseConfigs = (entries: readonly (typeof ConfigurationEntry.Type)[], owner: string) =>
        Effect.map(
            Effect.forEach(entries, (entry) =>
                Predicate.isString(entry) || entry.file === undefined
                    ? Effect.succeed([Predicate.isString(entry) ? entry : entry.name, Array.empty<XcconfigSource>()] as const)
                    : Effect.map(
                          UndefinedOr.match(pathOf(entry.file), {
                              onUndefined: () => Effect.succeed(Array.of<XcconfigSource>({ reference: { owner, setting: 'baseConfigurationReference', path: undefined }, assignments: [] })),
                              onDefined: (at) =>
                                  Effect.map(
                                      Xcconfig.layers(workspaceRoot, at),
                                      Array.map(({ path, includer, assignments }): XcconfigSource => ({ reference: includer === undefined ? { owner, setting: 'baseConfigurationReference', path } : { owner: includer, setting: '#include', path }, assignments })),
                                  ),
                          }),
                          (sources) => [entry.name, sources] as const,
                      ),
            ),
            (pairs) => new Map(pairs),
        );
    const projectBase = yield* loadBaseConfigs(decoded.configurations, 'project');
    const projectAssignments = Xcconfig.assignments(decoded['build-settings']);
    const [fileListCache, isFileCache, plistFeedCache] = yield* Effect.all([
        Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: (at: string) => NxWorkspace.read(resolve(workspaceRoot, at)) }),
        Cache.make({
            capacity: Number.POSITIVE_INFINITY,
            lookup: (at: string) =>
                fs.stat(resolve(workspaceRoot, at)).pipe(
                    Effect.map(({ type }) => type === 'File'),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                ),
        }),
        Cache.make({
            capacity: Number.POSITIVE_INFINITY,
            lookup: (plistPath: string) => NxWorkspace.read(resolve(workspaceRoot, plistPath)).pipe(Effect.mapError(failWith(plistPath, 'unreadable')), Effect.flatMap(Option.match({ onNone: () => Effect.undefined, onSome: (plistText) => readPlistString(plistPath, plistText, 'SUFeedURL') }))),
        }),
    ]);
    const evaluatedTargets = yield* Effect.forEach(
        decoded.targets,
        Effect.fnUntraced(function* (target) {
            const owner = `target ${target.name}`;
            const targetBase = yield* loadBaseConfigs(target['specialized-configurations'] ?? target.configurations ?? [], owner);
            const targetAssignments = Xcconfig.assignments(target['build-settings']);
            const scripted = [...target['build-phases'].flatMap((phase) => (Predicate.isString(phase) ? [] : [phase])), ...target['build-rules']];
            const perConfig = yield* Effect.forEach(
                configurations,
                Effect.fnUntraced(function* (configuration) {
                    const layers = [(projectBase.get(configuration) ?? []).flatMap(Struct.get('assignments')), projectAssignments, (targetBase.get(configuration) ?? []).flatMap(Struct.get('assignments')), targetAssignments];
                    const builtins: Record.ReadonlyRecord<string, string> = { SRCROOT: '.', PROJECT_DIR: '.', SOURCE_ROOT: '.', PROJECT_NAME: stemOf(container), TARGET_NAME: target.name, CONFIGURATION: configuration };
                    const defaults: Record.ReadonlyRecord<string, string> = { PRODUCT_NAME: target.name };
                    const resolvedSettings = new Map(
                        layers.flatMap((layer) => {
                            const active = layer.filter((a) => Record.toEntries(a.conditions).every(([key, pattern]) => key === 'config' && Glob.match(Glob.make(pattern), configuration)));
                            return Record.collect(Array.groupBy(active, Struct.get('name')), (name, matching) => [name, (matching.findLast((a) => Record.keys(a.conditions).length > 0) ?? Array.lastNonEmpty(matching)).value] as const);
                        }),
                    );
                    const valueOf = (name: string) => resolvedSettings.get(name);
                    const expand = (text: string) => Xcconfig.expand(text, (name) => builtins[name] ?? valueOf(name) ?? defaults[name]);
                    const resolved = (name: string) => Option.fromUndefinedOr(valueOf(name)).pipe(Option.map(expand));
                    const resolvedEntries = RESOLVED_SETTINGS.flatMap((setting) => {
                        const value = resolved(setting);
                        return Option.isNone(value) || value.value === '' ? [] : [{ setting, ref: { owner, setting, path: UndefinedOr.map(value.value, (at) => Xcconfig.locate(root, at)) } satisfies Reference }];
                    });
                    const located = (paths: readonly string[]) => paths.flatMap((path) => Array.fromNullishOr(UndefinedOr.map(expand(path), (at) => Xcconfig.locate(root, at))));
                    const fileLists = located(scripted.flatMap(Struct.get('lists')));
                    const listed = yield* Effect.forEach(fileLists, (at) =>
                        Effect.map(
                            Cache.get(fileListCache, at),
                            Option.match({
                                onNone: Array.empty<string>,
                                onSome: (text) =>
                                    located(
                                        text
                                            .split('\n')
                                            .map(String.trim)
                                            .filter((line) => String.isNonEmpty(line) && !line.startsWith('#')),
                                    ),
                            }),
                        ),
                    );
                    const inlineScripts = yield* Effect.filter(
                        Array.dedupe(
                            scripted
                                .flatMap(({ script }) => Array.fromNullishOr(script))
                                .flatMap((text) => text.matchAll(SCRIPT_PATH).toArray())
                                .flatMap(({ groups }) => Array.fromNullishOr(groups?.['path']))
                                .flatMap((raw) => Array.fromNullishOr(UndefinedOr.map(expand(raw), (at) => Xcconfig.locate(root, at))))
                                .filter(NxWorkspace.isWorkspacePath),
                        ),
                        (at) => Cache.get(isFileCache, at),
                        { concurrency: 'unbounded' },
                    );
                    const plistPath = resolvedEntries.find(({ setting }) => setting === 'INFOPLIST_FILE')?.ref.path;
                    const installable = target['product-type'] !== undefined && APPLICATION_TYPES.has(target['product-type']) && Option.getOrUndefined(resolved('SKIP_INSTALL')) !== 'YES';
                    const installed: readonly [string, string | undefined] | undefined = yield* installable
                        ? Effect.gen(function* () {
                              const rawFeed = plistPath === undefined ? undefined : yield* Cache.get(plistFeedCache, plistPath);
                              return yield* UndefinedOr.match(rawFeed !== undefined && rawFeed.length > 0 ? rawFeed : undefined, {
                                  onDefined: (feed) => {
                                      const expanded = expand(feed);
                                      return expanded !== undefined && expanded.length > 0 ? Effect.succeed([configuration, expanded] as const) : Effect.fail(new Cause.UnknownError(plistPath ?? container, `${plistPath ?? container} unresolved SUFeedURL`));
                                  },
                                  onUndefined: () =>
                                      Option.match(resolved('INFOPLIST_KEY_SUFeedURL'), {
                                          onNone: () => Effect.succeed([configuration, undefined] as const),
                                          onSome: (value) => (value === undefined ? Effect.fail(new Cause.UnknownError(container, 'INFOPLIST_KEY_SUFeedURL unresolved SUFeedURL')) : Effect.succeed([configuration, value || undefined] as const)),
                                      }),
                              });
                          })
                        : Effect.undefined;
                    return { installed, refs: resolvedEntries.map(Struct.get('ref')), fileLists, scriptFiles: [...located(scripted.flatMap(Struct.get('files'))), ...listed.flat(), ...inlineScripts] };
                }),
            );
            return {
                id: target.id,
                installed: Record.fromEntries(perConfig.flatMap(({ installed }) => (installed === undefined ? [] : [installed]))),
                references: [...[...targetBase.values()].flat().map(Struct.get('reference')), ...perConfig.flatMap(Struct.get('refs'))],
                fileLists: perConfig.flatMap(Struct.get('fileLists')),
                scriptFiles: perConfig.flatMap(Struct.get('scriptFiles')),
            };
        }),
    );
    const remoteProjects = [...decoded.targets.flatMap((target) => target.dependencies.flatMap((dep) => (!Predicate.isString(dep) && dep.project !== undefined ? Array.fromNullishOr(pathOf(dep.project)) : []))), ...decoded['imported-products'].flatMap(({ project }) => Array.fromNullishOr(pathOf(project)))];
    return {
        container,
        configurations,
        projects: Array.dedupe([...remoteProjects, ...locals.map(Struct.get('path'))]).toSorted(),
        products: Record.fromEntries(locals.map(({ resolvedIdentity, rawIdentity, path }) => [path, Array.dedupe((linkedByPackage[resolvedIdentity] ?? linkedByPackage[rawIdentity] ?? []).map((member) => member['product-name'])).toSorted()] as const)),
        buildFiles: builtFiles,
        fileLists: evaluatedTargets.flatMap(Struct.get('fileLists')),
        scriptFiles: Array.dedupe(evaluatedTargets.flatMap(Struct.get('scriptFiles'))).toSorted(),
        built: { configuration: decoded['default-configuration'], products: Record.fromEntries(evaluatedTargets.map(({ id, installed }) => [id, installed] as const)) } satisfies BuiltProject,
        references: [...[...projectBase.values()].flat().map(Struct.get('reference')), ...evaluatedTargets.flatMap(Struct.get('references'))],
    };
});

const XcodeProject = {
    analyze: Effect.fnUntraced(function* (workspaceRoot: string, containerFiles: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const distinct = Array.dedupe(containerFiles.map((file) => Xcconfig.locate('.', posix.dirname(file)))).toSorted();
        const projectAnalyses = yield* Effect.forEach(
            distinct.filter((at) => extname(at) === '.xcodeproj'),
            (container) =>
                analyzeProject(workspaceRoot, container).pipe(
                    Effect.result,
                    Effect.map((result) => [container, result] as const),
                ),
            { concurrency: 'unbounded' },
        );
        const built = new Map<string, BuiltProject>(Array.filterMap(projectAnalyses, ([container, result]) => Result.map(result, (analysis) => [container, analysis.built] as const)));
        const projectOutcomes = yield* Effect.forEach(
            projectAnalyses,
            ([container, result]) =>
                Result.match(result, {
                    onFailure: (error) => Effect.succeed([container, Result.fail(error)] as const),
                    onSuccess: (analysis) =>
                        parseSchemes(workspaceRoot, container, built).pipe(
                            Effect.flatMap((declared) => {
                                const references = [...analysis.references, ...declared.flatMap(Struct.get('references'))];
                                return checkReferences(
                                    workspaceRoot,
                                    {
                                        path: container,
                                        schemes: declared.map(Struct.get('scheme')),
                                        configurations: analysis.configurations,
                                        inputs: Array.dedupe([...references.flatMap(({ path }) => Array.fromNullishOr(path)), ...analysis.fileLists]).toSorted(),
                                        projects: analysis.projects,
                                        products: analysis.products,
                                        buildFiles: analysis.buildFiles,
                                        scriptFiles: analysis.scriptFiles,
                                    },
                                    references,
                                );
                            }),
                            Effect.result,
                            Effect.map((outcome) => [container, outcome] as const),
                        ),
                }),
            { concurrency: 'unbounded' },
        );
        const workspaceOutcomes = yield* Effect.forEach(
            distinct.filter((at) => extname(at) === '.xcworkspace'),
            (container) =>
                Effect.gen(function* () {
                    const dataFile = Xcconfig.locate(container, 'contents.xcworkspacedata');
                    const [rootEl] = yield* fs.readFileString(resolve(workspaceRoot, dataFile)).pipe(
                        Effect.mapError(failWith(dataFile, 'unreadable')),
                        Effect.flatMap((text) => parseXml(dataFile, text)),
                        Effect.flatMap((events) => selectXml(events, 'Workspace').pipe(Effect.mapError(failWith(dataFile, 'undecodable')))),
                    );
                    const root = posix.dirname(container);
                    const listed = rootEl === undefined ? [] : workspaceMembers(rootEl, root, root);
                    const declared = yield* parseSchemes(workspaceRoot, container, built);
                    const schemeRefs = declared.flatMap(Struct.get('references'));
                    return yield* checkReferences(
                        workspaceRoot,
                        {
                            path: container,
                            schemes: declared.map(Struct.get('scheme')),
                            configurations: Array.empty<string>(),
                            inputs: Array.dedupe(schemeRefs.flatMap(({ path }) => Array.fromNullishOr(path))).toSorted(),
                            projects: Array.dedupe(listed).toSorted(),
                            products: Record.empty<string, readonly string[]>(),
                            buildFiles: Array.empty<string>(),
                            scriptFiles: Array.empty<string>(),
                        },
                        [...schemeRefs, ...listed.map((member): Reference => ({ owner: 'workspace', setting: 'FileRef', path: member }))],
                    );
                }).pipe(
                    Effect.result,
                    Effect.map((outcome) => [container, outcome] as const),
                ),
            { concurrency: 'unbounded' },
        );
        const [containers, failures] = Array.partition([...projectOutcomes, ...workspaceOutcomes], ([container, result]) => Result.mapError(result, (failure) => [container, formatError(failure)] as const));
        return { containers, failures: Record.fromEntries(failures) };
    }),
    readVersion: Effect.fnUntraced(function* (text: string) {
        const parsed = yield* decodeJson5('project.xcproj', text, decodeProjectFile);
        const [settings, key] = VERSION_PATH;
        const value = parsed[settings][key];
        return Predicate.isString(value) && value.length > 0 ? value : yield* new Cause.UnknownError(key, `no ${key}`);
    }),
    writeVersion: Effect.fnUntraced(function* (text: string, version: string) {
        yield* decodeJson5('project.xcproj', text, decodeProjectFile);
        const edited = NxWorkspace.editJson(text, [[VERSION_PATH, version]]);
        const [removed, written] = yield* Effect.all([decodeJson5('project.xcproj', NxWorkspace.editJson(text, [[VERSION_PATH, undefined]]), decodeProjectFile), decodeJson5('project.xcproj', edited, decodeProjectFile)]);
        const [settings, key] = VERSION_PATH;
        return removed[settings][key] !== undefined || written[settings][key] !== version ? yield* new Cause.UnknownError(key, 'standard input rewritten') : edited;
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { XcodeProject };
