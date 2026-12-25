import { join, posix } from 'node:path';
import type { CreateNodesContext } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { inc, major, minor, minSatisfying, RANGE_PATTERN, validRange } from '@renovatebot/pep440';
import { Array, Effect, FileSystem, Formatter, Function, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LOCK = 'uv.lock';
const SEPARATORS = /[\-._]+/gv;
const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');
const UNSUPPORTED_TAG = /^(?:android|ios|maccatalyst|musllinux|tvos)_/iv;
const CPYTHON_MINOR = /^cp3(?<minor>\d+)$/v;
const SYSTEMS = { darwin: 'apple-darwin', linux: 'unknown-linux-gnu', win32: 'pc-windows-msvc' };
const ARCHITECTURES = { arm64: 'aarch64', x64: 'x86_64' };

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

class UvWorkspace {
    static readonly #graphs = new WeakMap<object, Map<string, ReturnType<typeof readWorkspace>>>();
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
        const closure = (follows: (source: string) => boolean) => {
            const { reachable } = Traversal(
                Record.keys(resolution),
                Record.toEntries(resolution).flatMap(([source, { dependencies }]) => (follows(source) ? dependencies.map(({ id }) => [source, id] as const) : [])),
            );
            return (ids: Iterable<string>) => new Set([...ids, ...reachable(ids)]);
        };
        this.id = workspace.id;
        this.outdatedReason = outdatedReason;
        this.members = members.map(({ id, name, path }) => ({ id, name, root: folder(path) }));
        this.resolution = resolution;
        this.localPackages = localPackages;
        this.reach = closure(Function.constTrue);
        this.directDependencies = closure((source) => source in localPackages || resolution[source]?.kind !== 'package');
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

    installations(folder: string, targets: readonly Target[], python?: string) {
        const selected = targets.length > 0 ? targets : NxWorkspace.Platform.literals.map((platform): Target => ({ platform }));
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
                    Effect.map(({ resolution }) => {
                        const { reachable } = Traversal(
                            Record.keys(this.resolution),
                            Record.toEntries(this.resolution).flatMap(([source, entry]) => (resolution[source] ?? entry).dependencies.map(({ id }) => [source, id] as const)),
                        );
                        return { platform, needsBuild, reach: reachable };
                    }),
                );
            },
            { concurrency: 'unbounded' },
        );
        return Effect.map(platformBuilds, (systems) => {
            const cache = new Map<string, { readonly names: readonly string[]; readonly compiled: readonly (typeof NxWorkspace.Platform.Type)[] }>();
            return (ids: readonly string[]) =>
                cache.getOrInsertComputed(Formatter.formatJson(ids.toSorted()), () => ({
                    names: Array.dedupe(
                        [...this.reach(ids)].flatMap((id) => {
                            const entry = this.resolution[id];
                            return entry?.source?.virtual === undefined ? Array.fromNullishOr(entry?.name) : [];
                        }),
                    ).toSorted(),
                    compiled: Array.dedupe(systems.filter(({ needsBuild, reach }) => !needsBuild.isDisjointFrom(new Set([...ids, ...reach(ids)]))).map(Struct.get('platform'))).toSorted(),
                }));
        });
    }

    // --- [SPECIFIERS]

    static readonly normalize = (name: string) => name.toLowerCase().replaceAll(SEPARATORS, '-');
    static readonly clauses = (spec: string) => [...spec.matchAll(CLAUSES)].flatMap(({ groups }) => Array.fromNullishOr(groups));
    static readonly isExactPin = (specifier: string) => {
        const parts = specifier.trim().startsWith('@') ? [] : specifier.split(',').map(String.trim).filter(String.isNonEmpty);
        return parts.length === 1 && validRange(specifier) && Option.exists(Array.head(UvWorkspace.clauses(parts.join(''))), ({ operator = '', prefix, version = '' }) => (operator === '==' || operator === '===') && prefix === undefined && !version.includes('*'));
    };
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readWorkspace = (workspaceRoot: string, root: string) => {
    const lock = posix.join(root, LOCK);
    const folder = join(workspaceRoot, root);
    const uv = (...args: readonly string[]) => runProcess(['uv', '--color', 'never', 'workspace', ...args], { cwd: folder, env: { UV_PROJECT_ENVIRONMENT: posix.join(LOCK, 'environment') } });
    const list = (...form: readonly string[]) => Effect.map(uv('list', '--project', '.', '--preview', ...form), ({ stdout }) => stdout.split(/\r?\n/v).filter(String.isNonEmpty));
    return uv('metadata', '--project', '.', '--frozen', '--output-version', 'preview', '--quiet').pipe(
        Effect.flatMap(({ stdout }) => NxWorkspace.decode(Metadata, lock)(stdout)),
        Effect.tap(({ members }) =>
            FileSystem.FileSystem.use((fs) => Effect.filter(members, ({ path }) => Effect.map(fs.exists(join(path, 'pyproject.toml')), (exists) => !exists), { concurrency: 'unbounded' })).pipe(
                Effect.filterOrFail(Array.isReadonlyArrayEmpty, (missingMembers) => NxError.of({ _tag: 'Mismatch', expected: 'the members of the workspace, run uv lock', actual: `${missingMembers.map(Struct.get('name')).join(', ')} without a pyproject.toml` }, lock)),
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
