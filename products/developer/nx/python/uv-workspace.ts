import { join, posix } from 'node:path';
import process from 'node:process';
import type { CreateNodesContext } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { inc, major, minor, minSatisfying, RANGE_PATTERN, validRange } from '@renovatebot/pep440';
import { Array, Effect, FileSystem, Formatter, Function, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import { Ini, Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');
const CPYTHON_MINOR = /^cp3(?<minor>\d+)$/v;
const SEPARATORS = /[\-._]+/gv;
const UNSUPPORTED_TAG = /^(?:android|ios|maccatalyst|musllinux|tvos)_/iv;

const ARCHITECTURES = { arm64: 'aarch64', x64: 'x86_64' };
const SYSTEMS = { darwin: 'apple-darwin', linux: 'unknown-linux-gnu', win32: 'pc-windows-msvc' };

// --- [TYPES] ---------------------------------------------------------------------------

type Target = { readonly platform: typeof NxWorkspace.Platform.Type; readonly arch?: keyof typeof ARCHITECTURES | undefined };

const Edge = Schema.Struct({ id: Schema.String });
const Tree = Schema.fromJsonString(Schema.Struct({ resolution: Schema.Record(Schema.String, Schema.Struct({ dependencies: Schema.Array(Edge) })) }));
const Variants = NxWorkspace.listOf(Schema.Struct({ name: Schema.String, id: Schema.String }));

const Metadata = Schema.Struct({
    members: Schema.Array(Schema.Struct({ name: Schema.String, path: Schema.String, id: Schema.String })),
    workspace: Schema.Struct({ path: Schema.String, id: Schema.String }),
    resolution: Schema.Record(
        Schema.String,
        Schema.Struct({
            kind: Schema.Unknown,
            name: Schema.optionalKey(Schema.String),
            version: Schema.optionalKey(Schema.String),
            source: Schema.optionalKey(Schema.Struct(Struct.Record(['editable', 'virtual', 'directory'] as const, Schema.optionalKey(Schema.String)))),
            dependencies: Schema.Array(Edge),
            optional_dependencies: Variants,
            dependency_groups: Variants,
            sdist: Schema.optionalKey(Schema.Unknown),
            wheels: NxWorkspace.listOf(Schema.Struct({ filename: Schema.String })),
        }),
    ),
}).pipe(Schema.fromJsonString);

const StringMap = Schema.Record(Schema.String, Schema.String);

const ProjectTable = Schema.Struct({
    ...Struct.Record(['version', 'requires-python'] as const, Schema.optionalKey(Schema.String)),
    ...Struct.Record(['classifiers', 'dynamic'] as const, Schema.optionalKey(Schema.Array(Schema.String))),
    ...Struct.Record(['scripts', 'gui-scripts'] as const, Schema.optionalKey(StringMap)),
    'entry-points': Schema.Record(Schema.String, StringMap).pipe(Schema.optionalKey),
});

const UvTool = Schema.Struct({
    environments: NxWorkspace.listOf(Schema.String),
    'cache-keys': NxWorkspace.listOf(Schema.Union([Schema.String, Schema.Struct(Struct.Record(['file', 'env'] as const, Schema.optionalKey(Schema.String)))])),
    conflicts: Schema.optionalKey(Schema.Unknown),
    index: Schema.Struct({ name: Schema.optionalKey(Schema.String), 'publish-url': Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
});

const Producer = Schema.Struct({ ...Struct.Record(['projects', 'platforms', 'archives'] as const, NxWorkspace.listOf(Schema.NonEmptyString)), configuration: Schema.Union([Schema.NonEmptyString, StringMap]).pipe(Schema.optionalKey) });
const Hooked = Schema.Struct({ hooks: Schema.Struct({ custom: Producer.pipe(Schema.optionalKey) }).pipe(Schema.optionalKey) });
const HatchTool = Schema.Struct({ build: Schema.Struct({ ...Hooked.fields, 'dev-mode-dirs': Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey), targets: Schema.Struct(Struct.Record(['sdist', 'wheel'] as const, Schema.optionalKey(Hooked))).pipe(Schema.optionalKey) }).pipe(Schema.optionalKey) });
const Pyproject = Schema.Struct({ project: Schema.optionalKey(ProjectTable), 'build-system': Schema.optionalKey(Schema.Struct({ 'build-backend': Schema.optionalKey(Schema.String) })), tool: Schema.Struct({ uv: Schema.optionalKey(UvTool), hatch: Schema.optionalKey(HatchTool) }).pipe(Schema.optionalKey) });

class UvWorkspace {
    static readonly Project = Schema.Struct({ project: Schema.optionalKey(Schema.Struct({ name: Schema.NonEmptyString, scripts: ProjectTable.fields.scripts })) });

    static readonly lockFile = 'uv.lock';
    static readonly manifest = 'pyproject.toml';
    static readonly version = { runtime: 'uv --color never --project . self version --short' };

    static readonly #graphs = new WeakMap<object, Map<string, ReturnType<typeof readWorkspace>>>();
    static readonly #settingsByGraph = new WeakMap<CreateNodesContext['nxJsonConfiguration'], Map<string, ReturnType<typeof readSettings>>>();

    readonly id: string;
    readonly outdatedReason: string | undefined;
    readonly members: readonly { readonly id: string; readonly name: string; readonly root: string }[];
    readonly resolution: (typeof Metadata.Type)['resolution'];
    readonly localPackages: Record.ReadonlyRecord<string, string>;
    readonly reach: (ids: Iterable<string>) => ReadonlySet<string>;
    readonly directDependencies: (ids: Iterable<string>) => ReadonlySet<string>;

    constructor(root: string, { members, workspace, resolution }: typeof Metadata.Type, outdatedReason?: string) {
        const folder = (path: string) => NxWorkspace.normalizeRoot(posix.join(root, NxWorkspace.relativize(workspace.path, path)));
        const localPackages = Record.getSomes(Record.map(resolution, ({ source }) => Option.map(Option.fromNullishOr(source?.editable ?? source?.virtual ?? source?.directory), folder)));
        this.id = workspace.id;
        this.outdatedReason = outdatedReason;
        this.members = members.map(({ id, name, path }) => ({ id, name, root: folder(path) }));
        this.resolution = resolution;
        this.localPackages = localPackages;
        this.reach = this.#closure();
        this.directDependencies = this.#closure({}, (source) => source in localPackages || resolution[source]?.kind !== 'package');
    }

    // --- [SELECTION]

    dependencies(id: string): readonly string[] {
        return this.resolution[id]?.dependencies.map(Struct.get('id')) ?? [];
    }

    extras(id: string): readonly string[] {
        return [id, ...(this.resolution[id]?.optional_dependencies.map(Struct.get('id')) ?? [])];
    }

    groups(id: string): (typeof Variants)['Type'] {
        return this.resolution[id]?.dependency_groups ?? [];
    }

    localDependencies(root: string): readonly string[] {
        const reachedIds = [...this.reach(this.members.filter((member) => member.root === root).map(Struct.get('id')))];
        return Array.dedupe(reachedIds.flatMap((id) => (this.resolution[id]?.source?.virtual === undefined ? Array.fromNullishOr(this.localPackages[id]) : [])).filter((dependencyRoot) => dependencyRoot !== root)).toSorted();
    }

    installations(folder: string, targets: readonly Target[], python?: string, nativePackages: ReadonlySet<string> = new Set()) {
        const selected = targets.length > 0 ? targets : NxWorkspace.Platform.literals.map((platform): Target => ({ platform }));
        const platforms = Array.dedupe(selected.map(Struct.get('platform'))).toSorted();
        const interpreter = python === undefined ? undefined : minor(python);
        const minorOf = (tag: string) => globalThis.Number(CPYTHON_MINOR.exec(tag)?.groups?.['minor']);
        const isLoadable = ({ pythons, abis }: { readonly pythons: readonly string[]; readonly abis: readonly string[] }): boolean => {
            const isStable = abis.includes('abi3') && pythons.some((tag) => minorOf(tag) <= (interpreter ?? 0));
            return abis.includes('none') ? pythons.some((tag) => /^(?:cp|py)3/v.test(tag)) : interpreter === undefined || isStable || abis.some((abi) => minorOf(abi) === interpreter);
        };
        const wheels = Record.map(this.resolution, (entry) =>
            entry.wheels
                .map(({ filename }) =>
                    filename
                        .replace(/\.whl$/v, '')
                        .split('-')
                        .slice(-3)
                        .map((tags) => tags.split('.')),
                )
                .map(([pythons = [], abis = [], systems = []]) => ({ pythons, abis, systems }))
                .filter(isLoadable)
                .flatMap(({ systems }) => systems.filter((tag) => !UNSUPPORTED_TAG.test(tag))),
        );
        const pending = (this.outdatedReason === undefined ? selected : [])
            .map(({ platform, arch }) => {
                const arches = arch === undefined ? Struct.keys(ARCHITECTURES) : [arch];
                return {
                    platform,
                    arch,
                    needsBuild: new Set(
                        Record.keys(
                            Record.filter(
                                wheels,
                                (tags, id) => this.resolution[id]?.sdist !== undefined && !arches.every((architecture) => tags.some((tag) => tag === 'any' || (Option.contains(NxWorkspace.platform(tag), platform) && (tag.endsWith('_universal2') || Option.contains(NxWorkspace.architecture(tag), architecture))))),
                            ),
                        ),
                    ),
                };
            })
            .filter(({ needsBuild }) => needsBuild.size > 0);
        const platformBuilds = Effect.forEach(
            pending,
            ({ platform, arch, needsBuild }) => {
                const triple = arch === undefined ? { darwin: 'macos', linux: 'linux', win32: 'windows' }[platform] : `${ARCHITECTURES[arch]}-${SYSTEMS[platform]}`;
                return runProcess(['uv', 'tree', '--quiet', '--frozen', '--project', '.', '--all-groups', '--format', 'json', '--python-platform', triple, ...Array.fromNullishOr(python).flatMap((version) => ['--python-version', version])], { cwd: folder }).pipe(
                    Effect.flatMap(({ stdout }) => NxWorkspace.decode(Tree, folder)(stdout)),
                    Effect.map(({ resolution }) => ({ platform, needsBuild, reach: this.#closure(resolution) })),
                );
            },
            { concurrency: 'unbounded' },
        );
        return Effect.map(platformBuilds, (systems) => {
            const resolve = (ids: readonly string[]) => {
                const reached = this.reach(ids);
                const names = reached.values().flatMap((id) => {
                    const entry = this.resolution[id];
                    return entry?.source?.virtual === undefined ? Array.fromNullishOr(entry?.name) : [];
                });
                const compiled = nativePackages.isDisjointFrom(reached) ? Array.dedupe(systems.flatMap(({ needsBuild, reach, platform }) => (needsBuild.isDisjointFrom(reach(ids)) ? [] : [platform]))).toSorted() : platforms;
                return { reached, names: Array.dedupe(names.toArray()).toSorted(), compiled };
            };
            const cache = new Map<string, ReturnType<typeof resolve>>();
            return (ids: readonly string[]) => cache.getOrInsertComputed(Formatter.formatJson(ids.toSorted()), () => resolve(ids));
        });
    }

    #closure(overrides: (typeof Tree.Type)['resolution'] = {}, follows: (source: string) => boolean = Function.constTrue) {
        const { reachable } = Traversal(
            Record.keys(this.resolution),
            Record.toEntries(this.resolution).flatMap(([source, entry]) => (follows(source) ? (overrides[source] ?? entry).dependencies.map(({ id }) => [source, id] as const) : [])),
        );
        return (ids: Iterable<string>) => {
            const seeds = Array.fromIterable(ids);
            return new Set([...seeds, ...reachable(seeds)]);
        };
    }

    // --- [SPECIFIERS]

    static readonly clauses = (spec: string) => [...spec.matchAll(CLAUSES)].flatMap(({ groups }) => Array.fromNullishOr(groups));

    static readonly isExactPin = (specifier: string) => {
        const parts = specifier.trim().startsWith('@') ? [] : specifier.split(',').map(String.trim).filter(String.isNonEmpty);
        return parts.length === 1 && validRange(specifier) && Option.exists(Array.head(UvWorkspace.clauses(parts.join(''))), ({ operator = '', prefix, version = '' }) => (operator === '==' || operator === '===') && prefix === undefined && !version.includes('*'));
    };

    static readonly normalize = (name: string) => name.toLowerCase().replaceAll(SEPARATORS, '-');

    static readonly python = (range: string | undefined): string | undefined =>
        Option.fromUndefinedOr(range).pipe(
            Option.flatMapNullishOr((spec) => {
                const bounds = UvWorkspace.clauses(spec)
                    .flatMap((groups) => Array.fromNullishOr(groups['version']))
                    .flatMap((bound) => [bound, ...Array.fromNullishOr(inc(bound, 'patch')), ...Array.fromNullishOr(inc(bound, 'minor'))]);
                return minSatisfying(bounds, spec);
            }),
            Option.map((lowest) => `${major(lowest)}.${minor(lowest)}`),
            Option.getOrUndefined,
        );

    // --- [READING]

    static readonly read = ({ nxJsonConfiguration, workspaceRoot }: Pick<CreateNodesContext, 'nxJsonConfiguration' | 'workspaceRoot'>, root: string) => UvWorkspace.#graphs.getOrInsertComputed(nxJsonConfiguration, () => new Map()).getOrInsertComputed(join(workspaceRoot, root), () => readWorkspace(workspaceRoot, root));

    static readonly settings = ({ nxJsonConfiguration, workspaceRoot }: Pick<CreateNodesContext, 'nxJsonConfiguration' | 'workspaceRoot'>, fileList: readonly string[], source: string) => {
        const settings = UvWorkspace.#settingsByGraph.getOrInsertComputed(nxJsonConfiguration, () => new Map());
        return Effect.validate(fileList, (file) => settings.getOrInsertComputed(join(workspaceRoot, file), readSettings).pipe(Effect.mapBoth({ onFailure: (cause) => ({ file, cause }), onSuccess: (value) => [file, value] as const })), { concurrency: 'unbounded' }).pipe(
            Effect.mapError((failures) => NxError.of({ _tag: 'Undecodable', detail: failures.map(({ file, cause }) => `${file}: ${cause.message}`).join(', ') }, source)),
        );
    };

    // --- [PACKAGING]

    static readonly delivery = (wheels: readonly string[], parts: readonly string[]) => {
        const cross = wheels.filter((wheel) => Option.contains(NxWorkspace.platform(wheel), 'win32'));
        const makers = Array.dedupe(Array.getSomes(Array.difference(wheels, cross).map(NxWorkspace.system))).toSorted();
        const made = parts.map((part) => ({ part, maker: Option.getOrUndefined(Option.filter(NxWorkspace.system(part), (system) => makers.includes(system))) ?? makers[0] }));
        const running = Option.getOrUndefined(NxWorkspace.system(`${process.platform}-${process.arch}`));
        return { cross, systems: Array.dedupe(made.flatMap(({ maker }) => Array.fromNullishOr(maker))), here: made.filter(({ maker = running }) => maker === running).map(Struct.get('part')) };
    };

    static readonly nativeBuilds = (builds: readonly (typeof Producer.Type)[], target: string) =>
        builds.flatMap(({ configuration: stated, projects, platforms }) => {
            const configuration = Predicate.isString(stated) ? stated : stated?.[process.platform];
            const { here } = UvWorkspace.delivery(platforms, platforms);
            return platforms.length === 0 || here.length > 0 ? [{ ...(configuration !== undefined && { configuration }), projects: [...projects], target }] : [];
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePyproject = Schema.decodeUnknownOption(Pyproject);

const readSettings = (file: string) =>
    FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(
        Effect.flatMap((text) => (posix.extname(file) === '.toml' ? Effect.fromResult(Toml.parse(text)) : Effect.succeed(Ini.parse(text)))),
        Effect.map((table) => {
            const doc = posix.basename(file) === UvWorkspace.manifest ? Option.getOrUndefined(decodePyproject(table)) : undefined;
            const hatch = doc?.tool?.hatch?.build;
            const { sdist, wheel } = hatch?.targets ?? {};
            const hooked = [hatch, sdist, wheel].some((target) => target?.hooks !== undefined);
            const producer = (target: typeof Hooked.Type | undefined) => {
                const custom = target?.hooks?.custom ?? hatch?.hooks?.custom;
                return custom !== undefined && custom.projects.length > 0 ? custom : undefined;
            };
            const binary = producer(wheel);
            const builds = Array.dedupe([producer(sdist), binary].filter(Predicate.isNotUndefined));
            return { table, doc, hooked, builds, platforms: binary?.platforms ?? [] };
        }),
        Effect.cached,
        Effect.runSync,
    );

const readWorkspace = (workspaceRoot: string, root: string) => {
    const lock = posix.join(root, UvWorkspace.lockFile);
    const folder = join(workspaceRoot, root);
    const uv = (...args: readonly string[]) => runProcess(['uv', '--color', 'never', 'workspace', ...args], { cwd: folder, env: { UV_PROJECT_ENVIRONMENT: posix.join(UvWorkspace.lockFile, 'environment') } });
    const list = (...form: readonly string[]) => Effect.map(uv('list', '--project', '.', '--preview', ...form), ({ lines }) => lines.filter(String.isNonEmpty));
    return uv('metadata', '--project', '.', '--frozen', '--output-version', 'preview', '--quiet').pipe(
        Effect.flatMap(({ stdout }) => NxWorkspace.decode(Metadata, lock)(stdout)),
        Effect.tap(({ members }) =>
            FileSystem.FileSystem.use((fs) => Effect.filter(members, ({ path }) => Effect.map(fs.exists(join(path, UvWorkspace.manifest)), (exists) => !exists), { concurrency: 'unbounded' })).pipe(
                Effect.filterOrFail(Array.isReadonlyArrayEmpty, (missingMembers) => NxError.of({ _tag: 'Mismatch', expected: 'the members of the workspace, run uv lock', actual: `${missingMembers.map(Struct.get('name')).join(', ')} without a ${UvWorkspace.manifest}` }, lock)),
            ),
        ),
        Effect.map((metadata) => new UvWorkspace(root, metadata)),
        Effect.catchIf(
            (error) => (Predicate.isTagged(error, 'NxError') ? error.reason._tag === 'Mismatch' : Predicate.isTagged(error, 'ProcessError') && error.reason._tag === 'Exited' && error.reason.code === 1),
            ({ message }) => Effect.map(Effect.all([list(), list('--paths')], { concurrency: 'unbounded' }), ([names, paths]) => new UvWorkspace(root, { members: Array.zipWith(names, paths, (name, path) => ({ id: path, name, path })), workspace: { path: folder, id: root }, resolution: {} }, message)),
        ),
        Effect.mapError(NxError.undecodable(lock)),
        Effect.cached,
        Effect.runSync,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { UvWorkspace };
