import { basename, extname, isAbsolute, posix, resolve } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Xcconfig } from '@rasm/nx/xcconfig';
import { Array, Cause, Effect, FileSystem, Function, Glob, Match, Option, Order, Predicate, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Json5, Xml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const VERSION_KEY = 'MARKETING_VERSION';
const SCRIPT_PATH = /\$(?:\((?:PROJECT_DIR|SOURCE_ROOT|SRCROOT)\)|\{(?:PROJECT_DIR|SOURCE_ROOT|SRCROOT)\}|PROJECT_DIR|SOURCE_ROOT|SRCROOT)\/(?<path>[^\s"$&';<>\\`\|]+)/gv;
const RESOLVED_SETTINGS = ['INFOPLIST_FILE', 'CODE_SIGN_ENTITLEMENTS'] as const;
const APPLICATION_TYPES: ReadonlySet<string | undefined> = new Set(['application', 'com.apple.product-type.application']);
const VIRTUAL_PREFIXES = ['<PRODUCTS>/', '<DEVELOPER>/', '<SDK>/', '<SOURCE_ROOT>/'] as const;
const DEPTHS: Partial<Record<Xml.Event['_tag'], number>> = { StartElement: 1, EndElement: -1 };

// --- [TYPES] ---------------------------------------------------------------------------

interface FileNode {
    readonly kind?: string;
    readonly name?: string;
    readonly path?: string;
    readonly id?: string;
    readonly 'target-membership'?: readonly unknown[];
    readonly children?: readonly FileNode[];
}

interface Reference {
    readonly owner: string;
    readonly setting: string;
    readonly path?: string | undefined;
}

const ScriptInputs = Schema.Struct({ files: NxWorkspace.listOf(Schema.String), lists: NxWorkspace.listOf(Schema.String), script: Schema.optionalKey(Schema.String) });
const BuildSettings = Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Array(Schema.String)])).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const FileReference = Schema.Union([Schema.String, Schema.Struct({ anchor: Schema.String, 'relative-path': Schema.optionalKey(Schema.String) })]);
const Configuration = Schema.Union([Schema.String, Schema.Struct({ name: Schema.NonEmptyString, file: Schema.optionalKey(FileReference) })]);
const FileNode: Schema.Codec<FileNode> = Schema.Struct({ ...Struct.Record(['kind', 'name', 'path', 'id'] as const, Schema.optionalKey(Schema.String)), 'target-membership': Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), children: Schema.suspend(() => FileNode).pipe(Schema.Array, Schema.optionalKey) });
const decodeProject = Schema.decodeUnknownEffect(
    Schema.Struct({
        'default-configuration': Schema.NonEmptyString,
        configurations: Schema.Array(Configuration),
        packages: NxWorkspace.listOf(Schema.Struct({ kind: Schema.String, path: Schema.optionalKey(Schema.String) })),
        files: NxWorkspace.listOf(FileNode),
        'imported-products': NxWorkspace.listOf(Schema.Struct({ project: FileReference })),
        targets: NxWorkspace.listOf(
            Schema.Struct({
                name: Schema.NonEmptyString,
                id: Schema.NonEmptyString,
                'product-type': Schema.optionalKey(Schema.String),
                configurations: Configuration.pipe(Schema.Array, Schema.optionalKey),
                'specialized-configurations': Configuration.pipe(Schema.Array, Schema.optionalKey),
                'build-settings': BuildSettings,
                'build-phases': NxWorkspace.listOf(Schema.Union([Schema.String, ScriptInputs.pipe(Schema.encodeKeys({ files: 'input-paths', lists: 'input-file-list-paths' }))])),
                'build-rules': NxWorkspace.listOf(ScriptInputs.pipe(Schema.encodeKeys({ files: 'input-files', lists: 'input-file-lists' }))),
                'package-product-members': NxWorkspace.listOf(Schema.Struct({ package: Schema.optionalKey(Schema.String), 'product-name': Schema.NonEmptyString })),
                dependencies: NxWorkspace.listOf(Schema.Union([Schema.String, Schema.Struct({ project: Schema.optionalKey(FileReference), package: Schema.optionalKey(Schema.String), 'product-name': Schema.optionalKey(Schema.NonEmptyString) })])),
            }),
        ),
        'build-settings': BuildSettings,
    }),
);
const Coverage = Schema.Struct({ codeCoverage: Schema.optionalKey(Schema.Boolean) }).pipe(Schema.optionalKey);
const decodeTestPlan = Schema.decodeUnknownEffect(
    Schema.Struct({ defaultOptions: Coverage, configurations: NxWorkspace.listOf(Schema.Struct({ options: Coverage })), testTargets: NxWorkspace.listOf(Schema.Struct({ target: Schema.Struct({ containerPath: Schema.String, identifier: Schema.String }), enabled: Schema.optionalKey(Schema.Boolean) })) }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

const stemOf = (path: string) => basename(path, extname(path));
const failWith = (origin: string, verb: string) => (error: unknown) => new Cause.UnknownError(error, `${origin} ${verb} ${Error.isError(error) ? error.message : globalThis.String(error)}`);
const readText = (workspaceRoot: string, file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(resolve(workspaceRoot, file))).pipe(Effect.mapError(failWith(file, 'unreadable')));
const decodeJson5 = <A, E, R>(file: string, text: string, decode: (value: unknown) => Effect.Effect<A, E, R>) => Json5.parse(text).pipe(Effect.fromResult, Effect.flatMap(decode), Effect.mapError(failWith(file, 'undecodable')));
const isStated = <A extends object>(held: string | A): held is A => !Predicate.isString(held);
const descend = (element: Xml.Element | undefined, ...path: readonly string[]) => Array.reduce(path, Array.fromNullishOr(element), (held, name) => held.flatMap(({ children }) => children.filter(isStated).filter((child) => child.name === name)));
const readRoot = Effect.fnUntraced(function* (workspaceRoot: string, file: string, name: string) {
    const text = yield* readText(workspaceRoot, file);
    const [root] = yield* Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString()), Stream.pipeThroughChannel(Xml.elements([name])), Stream.runCollect, Effect.mapError(failWith(file, 'undecodable')));
    return root;
});

const plistValues = Effect.fnUntraced(function* (text: string, key: string) {
    const events = yield* Stream.make(text).pipe(Stream.pipeThroughChannel(Xml.decodeString({ positions: true })), Stream.runCollect);
    const [, depths] = Array.mapAccum(events, 0, (depth, { _tag }) => [depth + (DEPTHS[_tag] ?? 0), depth]);
    const children = events.flatMap((event, index) => {
        const content = events[index + 1];
        return depths[index] === 2 && event._tag === 'StartElement' ? [{ ...event, text: content?._tag === 'Text' ? content.text : '' }] : [];
    });
    return children.flatMap(({ name, text: held }, index) => (index % 2 === 0 && name === 'key' && held.trim() === key ? Array.fromNullishOr(children[index + 1]) : []));
});

// --- [CONTAINERS]

const parseSchemes = Effect.fnUntraced(function* (workspaceRoot: string, container: string, built: ReadonlyMap<string, { readonly configuration: string; readonly installed: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string | undefined>> }>) {
    const sharedDir = Xcconfig.locate(container, 'xcshareddata/xcschemes');
    const entries = (yield* NxWorkspace.list(resolve(workspaceRoot, sharedDir))).filter((entry) => extname(entry) === '.xcscheme').toSorted();
    const place = (reference: string) => Xcconfig.locate(posix.dirname(container), reference.replace(/^container:/v, ''));
    const buildables = (parents: readonly Xml.Element[]) =>
        descend({ name: '', attributes: {}, children: parents.flatMap(Struct.get('children')) }, 'BuildableReference').flatMap(({ attributes: { ReferencedContainer: held, BlueprintIdentifier: target } }) => (held !== undefined && target !== undefined ? [{ container: place(held), target }] : []));
    return yield* Effect.forEach(
        entries,
        Effect.fnUntraced(function* (entry) {
            const file = Xcconfig.locate(sharedDir, entry);
            const name = stemOf(file);
            const root = yield* readRoot(workspaceRoot, file, 'Scheme');
            const configurationOf = (action: string) => descend(root, action)[0]?.attributes['buildConfiguration'];
            const buildEntries = descend(root, 'BuildAction', 'BuildActionEntries', 'BuildActionEntry');
            const selected = (flag: string) => buildables(buildEntries.filter(({ attributes }) => attributes[flag] === 'YES'));
            const testables = buildables(descend(root, 'TestAction', 'Testables', 'TestableReference').filter(({ attributes }) => attributes['skipped'] !== 'YES'));
            const plans = yield* Effect.forEach(
                descend(root, 'TestAction', 'TestPlans', 'TestPlanReference').flatMap(({ attributes }) => Array.fromNullishOr(attributes['reference']).map((reference) => ({ file: place(reference), default: attributes['default'] === 'YES' }))),
                Effect.fnUntraced(function* (plan) {
                    const text = yield* NxWorkspace.read(resolve(workspaceRoot, plan.file)).pipe(Effect.mapError(failWith(plan.file, 'unreadable')));
                    const { defaultOptions, configurations, testTargets } = yield* decodeJson5(
                        plan.file,
                        Option.getOrElse(text, () => '{}'),
                        decodeTestPlan,
                    );
                    return {
                        ...plan,
                        name: stemOf(plan.file),
                        entries: testTargets.filter(({ enabled }) => enabled !== false).map(({ target }) => ({ container: place(target.containerPath), target: target.identifier })),
                        ...([defaultOptions, ...configurations.map(Struct.get('options'))].some((held) => held?.codeCoverage === true) && { codeCoverage: true }),
                    };
                }),
            );
            const launch = configurationOf('LaunchAction');
            const archiving = selected('buildForArchiving');
            const archived = archiving.flatMap(({ container: at, target }) => Array.fromNullishOr(built.get(at)).map(({ configuration, installed }) => ({ configuration, feeds: installed[target] ?? {} })));
            const configuration = configurationOf('ArchiveAction') ?? archived[0]?.configuration;
            const matching = configuration === undefined ? [] : archived.filter(({ feeds }) => configuration in feeds).map(({ feeds }) => feeds[configuration]);
            const feed = matching.find(Predicate.isString);
            const building = buildables(buildEntries);
            const missing = building.filter(({ container: at, target }) => !(target in (built.get(at)?.installed ?? { [target]: {} })));
            return {
                scheme: {
                    name,
                    file,
                    containers: building.map(Struct.get('container')),
                    actions: { build: selected('buildForRunning'), analyze: selected('buildForAnalyzing'), test: [...selected('buildForTesting'), ...testables, ...plans.flatMap(Struct.get('entries'))], archive: archiving },
                    testBuilds: selected('buildForTesting'),
                    plans,
                    testables,
                    tests: plans.length > 0 || testables.length > 0,
                    configurations: Record.map({ build: 'LaunchAction', test: 'TestAction', analyze: 'AnalyzeAction' }, (action) => configurationOf(action) ?? 'Debug'),
                    ...(launch !== undefined && { launch }),
                    ...(configuration !== undefined && matching.length > 0 && { archive: { configuration, ...(feed !== undefined && { feed }) } }),
                },
                references: [...plans.map((plan): Reference => ({ owner: `scheme ${name}`, setting: 'TestPlanReference', path: plan.file })), ...missing.map(({ container: at, target }): Reference => ({ owner: `scheme ${name}`, setting: `BlueprintIdentifier ${target} in ${at}` }))],
            };
        }),
    );
});

const workspaceMembers = (element: Xml.Element, folder: string, root: string): readonly string[] =>
    element.children.filter(isStated).flatMap((child) => {
        const { kind = 'group', path = '' } = /^(?:(?<kind>[^:]*):)?(?<path>.*)$/sv.exec(child.attributes['location'] ?? '')?.groups ?? {};
        const bases: Record.ReadonlyRecord<string, string> = { group: folder, container: root, absolute: '/' };
        return Array.fromNullishOr(bases[kind])
            .map((base) => Xcconfig.locate(base, path))
            .flatMap((place) => (child.name === 'Group' ? workspaceMembers(child, place, root) : [place]));
    });

const readWorkspace = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const path = posix.dirname(file);
    const root = posix.dirname(path);
    const element = yield* readRoot(workspaceRoot, file, 'Workspace');
    const projects = Array.dedupe(element === undefined ? [] : workspaceMembers(element, root, root)).toSorted();
    return {
        path,
        file,
        configurations: Array.empty<string>(),
        projects,
        products: Record.empty<string, readonly string[]>(),
        buildFiles: Array.empty<string>(),
        scriptFiles: Array.empty<string>(),
        fileLists: Array.empty<string>(),
        built: { configuration: 'Debug', installed: Record.empty<string, Record.ReadonlyRecord<string, string | undefined>>() },
        references: projects.map((member): Reference => ({ owner: 'workspace', setting: 'FileRef', path: member })),
    };
});

const readProject = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const path = posix.dirname(file);
    const root = posix.dirname(path);
    const fs = yield* FileSystem.FileSystem;
    const project = yield* decodeJson5(path, yield* readText(workspaceRoot, file), decodeProject);
    const flatten = (items: readonly FileNode[], groupDir: string | undefined, prefix: readonly string[]): readonly { readonly names: string; readonly id?: string | undefined; readonly path?: string | undefined; readonly built: boolean }[] =>
        items.flatMap((node) => {
            const location = Match.value(node.path).pipe(
                Match.when(Predicate.isUndefined, () => groupDir),
                Match.when(String.startsWith('<PROJECT>/'), (held) => Xcconfig.locate(root, held.slice('<PROJECT>/'.length))),
                Match.when((held) => VIRTUAL_PREFIXES.some((tag) => held.startsWith(tag)), Function.constUndefined),
                Match.when(isAbsolute, posix.normalize),
                Match.orElse((held) => UndefinedOr.map(groupDir, (dir) => Xcconfig.locate(dir, held))),
            );
            const names = [...prefix, node.name ?? posix.basename(node.path ?? '')];
            return [{ names: names.join('/'), id: node.id, path: location, built: node.kind !== 'group' && (node['target-membership']?.length ?? 0) > 0 }, ...flatten(node.children ?? [], location, names)];
        });
    const flat = flatten(project.files, root, []);
    const located = new Map([...flat.toReversed().map(({ names, path: at }) => [names, at] as const), ...flat.toReversed().flatMap(({ id, path: at }) => (id === undefined ? [] : [[id, at] as const]))]);
    const pathOf = (reference: typeof FileReference.Type) => (Predicate.isString(reference) ? located.get(reference) : UndefinedOr.map(located.get(reference.anchor), (base) => Xcconfig.locate(base, reference['relative-path'] ?? '.')));
    const locals = project.packages.flatMap(({ kind, path: at }) => (kind === 'local' && at !== undefined ? [{ names: new Set([posix.basename(at).toLowerCase(), basename(resolve(workspaceRoot, Xcconfig.locate(root, at))).toLowerCase()]), path: Xcconfig.locate(root, at) }] : []));
    const dependencies = project.targets.flatMap((target) => target.dependencies.filter(isStated));
    const members = [...project.targets.flatMap(Struct.get('package-product-members')), ...dependencies].flatMap(({ package: owner = '', 'product-name': product }) => (product === undefined ? [] : [{ owner: owner.toLowerCase(), product }]));
    const configurations = project.configurations.map((entry) => (Predicate.isString(entry) ? entry : entry.name));
    const readBases = Effect.fnUntraced(function* (entries: readonly (typeof Configuration.Type)[], owner: string) {
        const read = yield* Effect.forEach(
            entries.filter(isStated).filter(({ file: held }) => held !== undefined),
            Effect.fnUntraced(function* ({ name, file: held = '' }) {
                const at = pathOf(held);
                const layers = at === undefined ? [] : yield* Xcconfig.layers(workspaceRoot, at);
                const unplaced: readonly Reference[] = at === undefined ? [{ owner, setting: 'baseConfigurationReference' }] : [];
                return { name, assignments: layers.flatMap(Struct.get('assignments')), references: [...unplaced, ...layers.map(({ path: layer, includer }): Reference => ({ owner: includer ?? owner, setting: includer === undefined ? 'baseConfigurationReference' : '#include', path: layer }))] };
            }),
        );
        return { references: read.flatMap(Struct.get('references')), assignmentsFor: (configuration: string) => read.findLast(({ name }) => name === configuration)?.assignments ?? [] };
    });
    const projectBase = yield* readBases(project.configurations, 'project');
    const targets = yield* Effect.forEach(
        project.targets,
        Effect.fnUntraced(function* (target) {
            const owner = `target ${target.name}`;
            const targetBase = yield* readBases(target['specialized-configurations'] ?? target.configurations ?? [], owner);
            const scripted = [...target['build-phases'].filter(isStated), ...target['build-rules']];
            const evaluated = yield* Effect.forEach(
                configurations,
                Effect.fnUntraced(function* (configuration) {
                    const layers = [projectBase.assignmentsFor(configuration), Xcconfig.assignments(project['build-settings']), targetBase.assignmentsFor(configuration), Xcconfig.assignments(target['build-settings'])];
                    const settings = new Map(
                        layers.flatMap((layer) => {
                            const active = layer.filter(({ conditions }) => Record.every(conditions, (pattern, key) => key === 'config' && Glob.match(Glob.make(pattern), configuration)));
                            return Record.collect(Array.groupBy(active, Struct.get('name')), (name, matching) => [name, (matching.findLast(({ conditions }) => !Record.isEmptyReadonlyRecord(conditions)) ?? Array.lastNonEmpty(matching)).value] as const);
                        }),
                    );
                    const builtins: Record.ReadonlyRecord<string, string> = { SRCROOT: '.', PROJECT_DIR: '.', SOURCE_ROOT: '.', PROJECT_NAME: stemOf(path), TARGET_NAME: target.name, CONFIGURATION: configuration };
                    const expand = (text: string) => Xcconfig.expand(text, (name) => builtins[name] ?? settings.get(name) ?? (name === 'PRODUCT_NAME' ? target.name : undefined));
                    const expanded = (name: string) => UndefinedOr.map(settings.get(name), expand);
                    const placed = (texts: readonly string[]) => texts.flatMap((text) => Array.fromNullishOr(UndefinedOr.map(expand(text), (at) => Xcconfig.locate(root, at))));
                    const references = RESOLVED_SETTINGS.filter((setting) => settings.has(setting) && expanded(setting) !== '').map((setting): Reference => ({ owner, setting, path: UndefinedOr.map(expanded(setting), (at) => Xcconfig.locate(root, at)) }));
                    const fileLists = placed(scripted.flatMap(Struct.get('lists')));
                    const lines = (yield* Effect.forEach(fileLists, (at) => NxWorkspace.read(resolve(workspaceRoot, at))))
                        .flatMap((text) =>
                            Option.getOrElse(text, () => '')
                                .split('\n')
                                .map(String.trim),
                        )
                        .filter((line) => String.isNonEmpty(line) && !line.startsWith('#'));
                    const called = placed(
                        scripted.flatMap(({ script = '' }) =>
                            script
                                .matchAll(SCRIPT_PATH)
                                .flatMap(({ groups }) => Array.fromNullishOr(groups?.['path']))
                                .toArray(),
                        ),
                    ).filter(NxWorkspace.isWorkspacePath);
                    const installable = APPLICATION_TYPES.has(target['product-type']) && expanded('SKIP_INSTALL') !== 'YES';
                    const plist = references.find(({ setting }) => setting === 'INFOPLIST_FILE')?.path;
                    const plistText = installable && plist !== undefined ? yield* NxWorkspace.read(resolve(workspaceRoot, plist)).pipe(Effect.mapError(failWith(plist, 'unreadable'))) : Option.none();
                    const values = yield* plistText.pipe(
                        Option.toArray,
                        Effect.forEach((text) => plistValues(text, 'SUFeedURL')),
                        Effect.mapError(failWith(plist ?? path, 'undecodable')),
                    );
                    const stated = values.flat().find(({ name, text }) => name === 'string' && text.length > 0)?.text;
                    const raw = stated ?? settings.get('INFOPLIST_KEY_SUFeedURL');
                    const feed = UndefinedOr.map(raw, expand);
                    yield* installable && raw !== undefined && (feed === undefined || (feed === '' && stated !== undefined)) ? Effect.fail(new Cause.UnknownError(raw, `${plist ?? path} unresolved SUFeedURL`)) : Effect.void;
                    return {
                        installed: installable ? [[configuration, feed === '' ? undefined : feed] as const] : [],
                        references,
                        fileLists,
                        scriptFiles: [
                            ...placed([...scripted.flatMap(Struct.get('files')), ...lines]),
                            ...(yield* Effect.filter(
                                Array.dedupe(called),
                                (at) =>
                                    Effect.map(
                                        Effect.option(fs.stat(resolve(workspaceRoot, at))),
                                        Option.exists(({ type }) => type === 'File'),
                                    ),
                                { concurrency: 'unbounded' },
                            )),
                        ],
                    };
                }),
            );
            return { id: target.id, installed: Record.fromEntries(evaluated.flatMap(Struct.get('installed'))), references: [...targetBase.references, ...evaluated.flatMap(Struct.get('references'))], fileLists: evaluated.flatMap(Struct.get('fileLists')), scriptFiles: evaluated.flatMap(Struct.get('scriptFiles')) };
        }),
    );
    const imported = [...dependencies, ...project['imported-products']].flatMap(({ project: held }) => (held === undefined ? [] : Array.fromNullishOr(pathOf(held))));
    return {
        path,
        file,
        configurations,
        projects: Array.dedupe([...imported, ...locals.map(Struct.get('path'))]).toSorted(),
        products: Record.fromIterableWith(locals, ({ names, path: at }) => [at, Array.dedupe(members.filter(({ owner }) => names.has(owner)).map(Struct.get('product'))).toSorted()] as const),
        buildFiles: Array.dedupe(flat.filter(Struct.get('built')).flatMap(({ path: at }) => Array.fromNullishOr(at))).toSorted(),
        scriptFiles: Array.dedupe(targets.flatMap(Struct.get('scriptFiles'))).toSorted(),
        fileLists: targets.flatMap(Struct.get('fileLists')),
        built: { configuration: project['default-configuration'], installed: Record.fromIterableWith(targets, ({ id, installed }) => [id, installed] as const) },
        references: [...projectBase.references, ...targets.flatMap(Struct.get('references'))],
    };
});

const XcodeProject = {
    plistValues,
    analyze: Effect.fnUntraced(function* (workspaceRoot: string, files: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const [opened, unread] = yield* Effect.partition(
            Array.sortWith(files.toSorted(), (file) => extname(posix.dirname(file)), Order.String),
            (file) => Effect.mapError(extname(posix.dirname(file)) === '.xcodeproj' ? readProject(workspaceRoot, file) : readWorkspace(workspaceRoot, file), (error) => ({ file, error })),
            { concurrency: 'unbounded' },
        );
        const built = new Map(opened.map(({ path, built: held }) => [path, held] as const));
        const [containers, refused] = yield* Effect.partition(
            opened,
            Effect.fnUntraced(
                function* ({ path, references, fileLists, projects, ...container }) {
                    const declared = yield* parseSchemes(workspaceRoot, path, built);
                    const stated = [...references, ...declared.flatMap(Struct.get('references'))];
                    const missing = yield* Effect.filter(stated, ({ path: at }) => (at === undefined ? Effect.succeed(true) : Effect.map(fs.exists(resolve(workspaceRoot, at)), (present) => !present)));
                    const findings = Array.dedupe(missing.map(({ owner, setting, path: at }) => (at === undefined ? `${owner} ${setting} resolves to nothing` : `${owner} ${setting}: ${at}`))).toSorted();
                    yield* findings.length === 0 ? Effect.void : Effect.fail(new Cause.UnknownError(path, `${path} missing ${findings.join(', ')}`));
                    return { ...container, path, projects, schemes: declared.map(Struct.get('scheme')), inputs: Array.difference(Array.dedupe([...stated.flatMap(({ path: at }) => Array.fromNullishOr(at)), ...fileLists]), projects).toSorted() };
                },
                (effect, { file }) => Effect.mapError(effect, (error) => ({ file, error })),
            ),
            { concurrency: 'unbounded' },
        );
        return { containers, failures: [...unread, ...refused] };
    }),
    readVersion: Effect.fnUntraced(function* (text: string) {
        const { [VERSION_KEY]: version } = (yield* decodeJson5('project.xcproj', text, decodeProject))['build-settings'];
        return Predicate.isString(version) && version.length > 0 ? version : yield* new Cause.UnknownError(VERSION_KEY, `no ${VERSION_KEY}`);
    }),
    writeVersion: (text: string, version: string) => NxWorkspace.editJson(text, [[['build-settings', VERSION_KEY], version]]),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { XcodeProject };
