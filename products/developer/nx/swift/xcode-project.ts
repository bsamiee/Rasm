import { basename, extname, isAbsolute, posix, resolve } from 'node:path';
import { NxWorkspace } from '@rasm/nx/workspace';
import { parseXml, XmlElement } from '@rgrove/parse-xml';
import { Array, Cause, Effect, FileSystem, Function, Match, Option, Order, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import { Json5, Xml } from 'effect/encoding';
import { Xcconfig } from '#/xcconfig';

// --- [VALUES] --------------------------------------------------------------------------

const VERSION_KEY = 'MARKETING_VERSION';
const SCRIPT_PATH = /\$(?:\((?:PROJECT_DIR|SOURCE_ROOT|SRCROOT)\)|\{(?:PROJECT_DIR|SOURCE_ROOT|SRCROOT)\}|PROJECT_DIR|SOURCE_ROOT|SRCROOT)\/(?<path>[^\s"$&';<>\\`\|]+)/gv;
const PATH_SETTINGS = ['INFOPLIST_FILE', 'CODE_SIGN_ENTITLEMENTS'] as const;
const APPLICATION_TYPES: ReadonlySet<string | undefined> = new Set(['application', 'com.apple.product-type.application']);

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
const isStated = <A extends object>(value: string | A): value is A => !Predicate.isString(value);
const descend = (element: Xml.Element, ...path: readonly string[]) => Array.reduce(path, [element], (elements, name) => elements.flatMap(Xml.children(name)));
const readRoot = (workspaceRoot: string, file: string) => Effect.flatMap(readText(workspaceRoot, file), (text) => Xml.parse(text).pipe(Effect.fromResult, Effect.mapError(failWith(file, 'undecodable'))));
const elementsOf = ({ children }: Pick<XmlElement, 'children'>) => children.filter((child) => child instanceof XmlElement);
const plistValues = (text: string, key: string) =>
    Effect.map(Effect.try({ try: () => parseXml(text, { includeOffsets: true }), catch: (cause) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : 'no XML') }), ({ root }) => {
        const children = Array.fromNullishOr(root).flatMap(elementsOf).flatMap(elementsOf);
        return children.filter((_, index) => index % 2 === 1 && children[index - 1]?.name === 'key' && children[index - 1]?.text.trim() === key);
    });

// --- [CONTAINERS]

const readSchemes = Effect.fnUntraced(function* (workspaceRoot: string, container: string, projectDefaults: ReadonlyMap<string, { readonly configuration: string; readonly installed: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string | undefined>> }>) {
    const sharedDir = Xcconfig.locate(container, 'xcshareddata/xcschemes');
    const entries = (yield* NxWorkspace.listOptional(resolve(workspaceRoot, sharedDir))).filter((entry) => extname(entry) === '.xcscheme').toSorted();
    const place = (reference: string) => Xcconfig.locate(posix.dirname(container), reference.replace(/^container:/v, ''));
    const buildables = (parents: readonly Xml.Element[]) => parents.flatMap(Xml.children('BuildableReference')).flatMap(({ attributes: { ReferencedContainer: containerPath, BlueprintIdentifier: target } }) => (containerPath !== undefined && target !== undefined ? [{ container: place(containerPath), target }] : []));
    return yield* Effect.forEach(
        entries,
        Effect.fnUntraced(function* (entry) {
            const file = Xcconfig.locate(sharedDir, entry);
            const name = stemOf(file);
            const root = yield* readRoot(workspaceRoot, file);
            const configurationOf = (action: string) => descend(root, action)[0]?.attributes['buildConfiguration'];
            const buildEntries = descend(root, 'BuildAction', 'BuildActionEntries', 'BuildActionEntry');
            const selectBuildables = (flag: string) => buildables(buildEntries.filter(({ attributes }) => attributes[flag] === 'YES'));
            const testables = buildables(descend(root, 'TestAction', 'Testables', 'TestableReference').filter(({ attributes }) => attributes['skipped'] !== 'YES'));
            const plans = yield* Effect.forEach(
                descend(root, 'TestAction', 'TestPlans', 'TestPlanReference').flatMap(({ attributes }) => Array.fromNullishOr(attributes['reference']).map((reference) => ({ file: place(reference), default: attributes['default'] === 'YES' }))),
                Effect.fnUntraced(function* (plan) {
                    const text = yield* NxWorkspace.readOptional(resolve(workspaceRoot, plan.file)).pipe(Effect.mapError(failWith(plan.file, 'unreadable')));
                    const { defaultOptions, configurations, testTargets } = yield* decodeJson5(
                        plan.file,
                        Option.getOrElse(text, () => '{}'),
                        decodeTestPlan,
                    );
                    return {
                        ...plan,
                        name: stemOf(plan.file),
                        entries: testTargets.filter(({ enabled }) => enabled !== false).map(({ target }) => ({ container: place(target.containerPath), target: target.identifier })),
                        ...([defaultOptions, ...configurations.map(Struct.get('options'))].some((options) => options?.codeCoverage === true) && { codeCoverage: true }),
                    };
                }),
            );
            const launchConfiguration = configurationOf('LaunchAction');
            const archiving = selectBuildables('buildForArchiving');
            const archiveTargets = archiving.flatMap(({ container: containerPath, target }) => Array.fromNullishOr(projectDefaults.get(containerPath)).map(({ configuration, installed }) => ({ configuration, feeds: installed[target] ?? {} })));
            const configuration = configurationOf('ArchiveAction') ?? archiveTargets[0]?.configuration;
            const matching = configuration === undefined ? [] : archiveTargets.filter(({ feeds }) => configuration in feeds).map(({ feeds }) => feeds[configuration]);
            const feed = matching.find(Predicate.isString);
            const building = buildables(buildEntries);
            const missing = building.filter(({ container: containerPath, target }) => !(target in (projectDefaults.get(containerPath)?.installed ?? { [target]: {} })));
            return {
                scheme: {
                    name,
                    file,
                    containers: building.map(Struct.get('container')),
                    actions: { build: selectBuildables('buildForRunning'), analyze: selectBuildables('buildForAnalyzing'), test: [...selectBuildables('buildForTesting'), ...testables, ...plans.flatMap(Struct.get('entries'))], archive: archiving },
                    buildForTesting: selectBuildables('buildForTesting'),
                    plans,
                    testables,
                    hasTests: plans.length > 0 || testables.length > 0,
                    configurations: Record.map({ build: 'LaunchAction', test: 'TestAction', analyze: 'AnalyzeAction' }, (action) => configurationOf(action) ?? 'Debug'),
                    ...(launchConfiguration !== undefined && { launchConfiguration }),
                    ...(configuration !== undefined && matching.length > 0 && { archive: { configuration, ...(feed !== undefined && { feed }) } }),
                },
                references: [...plans.map((plan): Reference => ({ owner: `scheme ${name}`, setting: 'TestPlanReference', path: plan.file })), ...missing.map(({ container: containerPath, target }): Reference => ({ owner: `scheme ${name}`, setting: `BlueprintIdentifier ${target} in ${containerPath}` }))],
            };
        }),
    );
});

const workspaceMembers = (element: Xml.Element, folder: string, root: string): readonly string[] =>
    Xml.children(element, '*').flatMap((child) => {
        const { kind = 'group', path = '' } = /^(?:(?<kind>[^:]*):)?(?<path>.*)$/sv.exec(child.attributes['location'] ?? '')?.groups ?? {};
        const bases: Record.ReadonlyRecord<string, string> = { group: folder, container: root, absolute: '/' };
        return Array.fromNullishOr(bases[kind])
            .map((base) => Xcconfig.locate(base, path))
            .flatMap((place) => (child.name === 'Group' ? workspaceMembers(child, place, root) : [place]));
    });

const readWorkspace = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const path = posix.dirname(file);
    const root = posix.dirname(path);
    const referencedContainers = Array.dedupe(workspaceMembers(yield* readRoot(workspaceRoot, file), root, root)).toSorted();
    return {
        path,
        file,
        configurations: Array.empty<string>(),
        referencedContainers,
        packageProducts: Record.empty<string, readonly string[]>(),
        buildFiles: Array.empty<string>(),
        scriptFiles: Array.empty<string>(),
        fileLists: Array.empty<string>(),
        defaults: { configuration: 'Debug', installed: Record.empty<string, Record.ReadonlyRecord<string, string | undefined>>() },
        references: referencedContainers.map((member): Reference => ({ owner: 'workspace', setting: 'FileRef', path: member })),
    };
});

const readProject = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const path = posix.dirname(file);
    const root = posix.dirname(path);
    const fs = yield* FileSystem.FileSystem;
    const project = yield* decodeJson5(path, yield* readText(workspaceRoot, file), decodeProject);
    const flatten = (items: readonly FileNode[], groupDir: string | undefined, prefix: readonly string[]): readonly { readonly names: string; readonly id?: string | undefined; readonly path?: string | undefined; readonly isBuilt: boolean }[] =>
        items.flatMap((node) => {
            const location = Match.value(node.path).pipe(
                Match.when(Predicate.isUndefined, () => groupDir),
                Match.when(String.startsWith('<PROJECT>/'), (filePath) => Xcconfig.locate(root, filePath.slice('<PROJECT>/'.length))),
                Match.when(String.startsWith('<'), Function.constUndefined),
                Match.when(isAbsolute, posix.normalize),
                Match.orElse((filePath) => UndefinedOr.map(groupDir, (dir) => Xcconfig.locate(dir, filePath))),
            );
            const names = [...prefix, node.name ?? posix.basename(node.path ?? '')];
            return [{ names: names.join('/'), id: node.id, path: location, isBuilt: node.kind !== 'group' && (node['target-membership']?.length ?? 0) > 0 }, ...flatten(node.children ?? [], location, names)];
        });
    const flat = flatten(project.files, root, []);
    const locations = new Map([...flat.toReversed().map(({ names, path: filePath }) => [names, filePath] as const), ...flat.toReversed().flatMap(({ id, path: filePath }) => (id === undefined ? [] : [[id, filePath] as const]))]);
    const pathOf = (reference: typeof FileReference.Type) => (Predicate.isString(reference) ? locations.get(reference) : UndefinedOr.map(locations.get(reference.anchor), (base) => Xcconfig.locate(base, reference['relative-path'] ?? '.')));
    const locals = project.packages.flatMap(({ kind, path: packagePath }) =>
        kind === 'local' && packagePath !== undefined ? [{ names: new Set([posix.basename(packagePath).toLowerCase(), basename(resolve(workspaceRoot, Xcconfig.locate(root, packagePath))).toLowerCase()]), path: Xcconfig.locate(root, packagePath) }] : [],
    );
    const dependencies = project.targets.flatMap((target) => target.dependencies.filter(isStated));
    const members = [...project.targets.flatMap(Struct.get('package-product-members')), ...dependencies].flatMap(({ package: owner = '', 'product-name': product }) => (product === undefined ? [] : [{ owner: owner.toLowerCase(), product }]));
    const configurations = project.configurations.map((entry) => (Predicate.isString(entry) ? entry : entry.name));
    const readBases = Effect.fnUntraced(function* (entries: readonly (typeof Configuration.Type)[], owner: string) {
        const read = yield* Effect.forEach(
            entries.filter(isStated).filter(({ file: reference }) => reference !== undefined),
            Effect.fnUntraced(function* ({ name, file: reference = '' }) {
                const baseFile = pathOf(reference);
                const { files, assignments } = baseFile === undefined ? { files: [{ path: undefined, includer: undefined }], assignments: [] } : yield* Xcconfig.read(workspaceRoot, baseFile);
                return { name, assignments, references: files.map(({ path: filePath, includer }): Reference => ({ owner: includer ?? owner, setting: includer === undefined ? 'baseConfigurationReference' : '#include', path: filePath })) };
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
            const scripts = [...target['build-phases'].filter(isStated), ...target['build-rules']];
            const evaluations = yield* Effect.forEach(
                configurations,
                Effect.fnUntraced(function* (configuration) {
                    const builtins: Record.ReadonlyRecord<string, string> = { SRCROOT: '.', PROJECT_DIR: '.', SOURCE_ROOT: '.', PROJECT_NAME: stemOf(path), TARGET_NAME: target.name, PRODUCT_NAME: target.name, CONFIGURATION: configuration };
                    const assignments = [...projectBase.assignmentsFor(configuration), ...Xcconfig.assignments(project['build-settings']), ...targetBase.assignmentsFor(configuration), ...Xcconfig.assignments(target['build-settings'])];
                    const evaluate = (conditions?: Record.ReadonlyRecord<'sdk' | 'arch', string>) => Xcconfig.evaluate(assignments, { conditions: { config: configuration, target: target.name, ...conditions }, unstated: (name) => builtins[name] });
                    const sdk = evaluate()
                        .setting('SDKROOT')
                        .pipe(
                            Option.filter((value) => value !== '' && value !== 'auto'),
                            Option.getOrElse(() => 'macosx'),
                        );
                    const settings = evaluate({ sdk, arch: 'arm64' });
                    const resolvePaths = (texts: readonly string[]) => texts.flatMap((text) => Option.toArray(Option.map(settings.expand(text), (filePath) => Xcconfig.locate(root, filePath))));
                    const references = PATH_SETTINGS.filter((setting) => settings.states(setting) && !Option.contains(settings.setting(setting), '')).map((setting): Reference => ({ owner, setting, path: Option.getOrUndefined(Option.map(settings.setting(setting), (filePath) => Xcconfig.locate(root, filePath))) }));
                    const fileLists = resolvePaths(scripts.flatMap(Struct.get('lists')));
                    const lines = (yield* Effect.forEach(fileLists, (fileList) => NxWorkspace.readOptional(resolve(workspaceRoot, fileList))))
                        .flatMap((text) =>
                            Option.getOrElse(text, () => '')
                                .split('\n')
                                .map(String.trim),
                        )
                        .filter((line) => String.isNonEmpty(line) && !line.startsWith('#'));
                    const calledScripts = resolvePaths(
                        scripts.flatMap(({ script = '' }) =>
                            script
                                .matchAll(SCRIPT_PATH)
                                .flatMap(({ groups }) => Array.fromNullishOr(groups?.['path']))
                                .toArray(),
                        ),
                    ).filter(NxWorkspace.isWorkspacePath);
                    const installable = APPLICATION_TYPES.has(target['product-type']) && !Option.contains(settings.setting('SKIP_INSTALL'), 'YES');
                    const plist = references.find(({ setting }) => setting === 'INFOPLIST_FILE')?.path;
                    const plistText = installable && plist !== undefined ? yield* NxWorkspace.readOptional(resolve(workspaceRoot, plist)).pipe(Effect.mapError(failWith(plist, 'unreadable'))) : Option.none();
                    const values = yield* plistText.pipe(
                        Option.toArray,
                        Effect.forEach((text) => plistValues(text, 'SUFeedURL')),
                        Effect.mapError(failWith(plist ?? path, 'undecodable')),
                    );
                    const declaredFeed = values.flat().find(({ name, text }) => name === 'string' && text.length > 0)?.text;
                    const feed = declaredFeed === undefined ? settings.setting('INFOPLIST_KEY_SUFeedURL') : Option.filter(settings.expand(declaredFeed), String.isNonEmpty);
                    yield* installable && Option.isNone(feed) && (declaredFeed !== undefined || settings.states('INFOPLIST_KEY_SUFeedURL')) ? Effect.fail(new Cause.UnknownError(declaredFeed, `${plist ?? path} unresolved SUFeedURL`)) : Effect.void;
                    return {
                        installed: installable ? [[configuration, Option.getOrUndefined(Option.filter(feed, String.isNonEmpty))] as const] : [],
                        references,
                        fileLists,
                        scriptFiles: [
                            ...resolvePaths([...scripts.flatMap(Struct.get('files')), ...lines]),
                            ...(yield* Effect.filter(
                                Array.dedupe(calledScripts),
                                (filePath) =>
                                    Effect.map(
                                        Effect.option(fs.stat(resolve(workspaceRoot, filePath))),
                                        Option.exists(({ type }) => type === 'File'),
                                    ),
                                { concurrency: 'unbounded' },
                            )),
                        ],
                    };
                }),
            );
            return {
                id: target.id,
                installed: Record.fromEntries(evaluations.flatMap(Struct.get('installed'))),
                references: [...targetBase.references, ...evaluations.flatMap(Struct.get('references'))],
                fileLists: evaluations.flatMap(Struct.get('fileLists')),
                scriptFiles: evaluations.flatMap(Struct.get('scriptFiles')),
            };
        }),
    );
    const importedProjects = [...dependencies, ...project['imported-products']].flatMap(({ project: reference }) => (reference === undefined ? [] : Array.fromNullishOr(pathOf(reference))));
    return {
        path,
        file,
        configurations,
        referencedContainers: Array.dedupe([...importedProjects, ...locals.map(Struct.get('path'))]).toSorted(),
        packageProducts: Record.fromIterableWith(locals, ({ names, path: packagePath }) => [packagePath, Array.dedupe(members.filter(({ owner }) => names.has(owner)).map(Struct.get('product'))).toSorted()] as const),
        buildFiles: Array.dedupe(flat.filter(Struct.get('isBuilt')).flatMap(({ path: filePath }) => Array.fromNullishOr(filePath))).toSorted(),
        scriptFiles: Array.dedupe(targets.flatMap(Struct.get('scriptFiles'))).toSorted(),
        fileLists: targets.flatMap(Struct.get('fileLists')),
        defaults: { configuration: project['default-configuration'], installed: Record.fromIterableWith(targets, ({ id, installed }) => [id, installed] as const) },
        references: [...projectBase.references, ...targets.flatMap(Struct.get('references'))],
    };
});

const XcodeProject = {
    plistValues,
    read: Effect.fnUntraced(function* (workspaceRoot: string, files: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const [opened, unread] = yield* Effect.partition(
            Array.sortWith(files.toSorted(), (file) => extname(posix.dirname(file)), Order.String),
            (file) => Effect.mapError(extname(posix.dirname(file)) === '.xcodeproj' ? readProject(workspaceRoot, file) : readWorkspace(workspaceRoot, file), (error) => ({ file, error })),
            { concurrency: 'unbounded' },
        );
        const projectDefaults = new Map(opened.map(({ path, defaults }) => [path, defaults] as const));
        const [containers, containerFailures] = yield* Effect.partition(
            opened,
            Effect.fnUntraced(
                function* ({ path, references, fileLists, referencedContainers, ...container }) {
                    const schemeReadings = yield* readSchemes(workspaceRoot, path, projectDefaults);
                    const fileReferences = [...references, ...schemeReadings.flatMap(Struct.get('references'))];
                    const missing = yield* Effect.filter(fileReferences, ({ path: filePath }) => (filePath === undefined ? Effect.succeed(true) : Effect.map(fs.exists(resolve(workspaceRoot, filePath)), (present) => !present)));
                    const findings = Array.dedupe(missing.map(({ owner, setting, path: filePath }) => (filePath === undefined ? `${owner} ${setting} resolves to nothing` : `${owner} ${setting}: ${filePath}`))).toSorted();
                    yield* findings.length === 0 ? Effect.void : Effect.fail(new Cause.UnknownError(path, `${path} missing ${findings.join(', ')}`));
                    return { ...container, path, referencedContainers, schemes: schemeReadings.map(Struct.get('scheme')), inputs: Array.difference(Array.dedupe([...fileReferences.flatMap(({ path: filePath }) => Array.fromNullishOr(filePath)), ...fileLists]), referencedContainers).toSorted() };
                },
                (effect, { file }) => Effect.mapError(effect, (error) => ({ file, error })),
            ),
            { concurrency: 'unbounded' },
        );
        return { containers, failures: [...unread, ...containerFailures] };
    }),
    readVersion: Effect.fnUntraced(function* (text: string) {
        const { [VERSION_KEY]: version } = (yield* decodeJson5('project.xcproj', text, decodeProject))['build-settings'];
        return Predicate.isString(version) && version.length > 0 ? version : yield* new Cause.UnknownError(VERSION_KEY, `no ${VERSION_KEY}`);
    }),
    writeVersion: (text: string, version: string) => NxWorkspace.editJson(text, [[['build-settings', VERSION_KEY], version]]),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { XcodeProject };
