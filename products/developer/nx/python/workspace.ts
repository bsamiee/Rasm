import { join, posix } from 'node:path';
import { platform } from 'node:process';
import type { CreateNodesContext } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { inc, major, minor, minSatisfying, RANGE_PATTERN } from '@renovatebot/pep440';
import { Array, Effect, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LOCK = 'uv.lock';
const REFUSED = 1;
const METADATA = ['uv', '--color', 'never', 'workspace', 'metadata', '--project', '.', '--frozen', '--output-version', 'preview', '--quiet'] as const;
const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');
const SYSTEMS = /sys_platform\s*==\s*["'](?<system>[^"']+)["']/gv;
const WHEEL_TAGS = /-(?<python>[^\-]+)-(?<abi>[^\-]+)-(?<system>[^\-]+)\.whl$/v;
const WHEEL_SYSTEMS: Record.ReadonlyRecord<string, string> = { darwin: 'macosx', linux: 'linux', win32: 'win' };

// --- [TYPES] ---------------------------------------------------------------------------

const Variants = Schema.Struct({ name: Schema.String, id: Schema.String }).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])));
const Distribution = Schema.Struct({
    kind: Schema.Union([Schema.Literals(['package', 'workspace']), Schema.Record(Schema.String, Schema.String)]),
    name: Schema.optionalKey(Schema.String),
    version: Schema.optionalKey(Schema.String),
    source: Schema.optionalKey(Schema.Struct(Struct.Record(['editable', 'virtual', 'directory'] as const, Schema.optionalKey(Schema.String)))),
    dependencies: Schema.Array(Schema.Struct({ id: Schema.String, marker: Schema.optionalKey(Schema.String) })),
    optional_dependencies: Variants,
    dependency_groups: Variants,
    sdist: Schema.optionalKey(Schema.Unknown),
    wheels: Schema.Struct({ filename: Schema.String }).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
});
const Metadata = Schema.Struct({
    members: Schema.Array(Schema.Struct({ name: Schema.String, path: Schema.String, id: Schema.String })),
    workspace: Schema.Struct({ path: Schema.String, id: Schema.String }),
    requires_python: Schema.optionalKey(Schema.String),
    resolution: Schema.Record(Schema.String, Distribution),
}).pipe(Schema.fromJsonString);

class UvWorkspace {
    static readonly #graphs = new WeakMap<object, Map<string, ReturnType<typeof resolved>>>();
    readonly #resolution: (typeof Metadata.Type)['resolution'];
    readonly #active: (ids: Iterable<string>) => ReadonlySet<string>;
    readonly #interpreter: string | undefined;
    readonly id: string;
    readonly stale: string | undefined;
    readonly members: readonly { readonly id: string; readonly name: string; readonly root: string }[];
    readonly distributions: ReadonlyMap<string, typeof Distribution.Type>;
    readonly locals: Record.ReadonlyRecord<string, string>;
    readonly reach: (ids: Iterable<string>) => ReadonlySet<string>;
    readonly declared: (ids: Iterable<string>) => ReadonlySet<string>;

    constructor(root: string, { members, workspace, requires_python: range, resolution }: typeof Metadata.Type, stale?: string) {
        const folder = (at: string) => NxWorkspace.normalizeRoot(posix.join(root, NxWorkspace.relativize(workspace.path, at)));
        const edges = Record.toEntries(resolution).flatMap(([source, { dependencies }]) => dependencies.map(({ id, marker }) => ({ source, id, systems: UvWorkspace.systems(marker) })));
        const closure = (kept: typeof edges) => {
            const { reach } = Reach(
                Record.keys(resolution),
                kept.map(({ source, id }) => [source, id] as const),
            );
            return (ids: Iterable<string>) => new Set([...ids, ...reach(ids)]);
        };
        this.#resolution = resolution;
        this.#active = closure(edges.filter(({ systems }) => systems.length === 0 || systems.includes(platform)));
        this.#interpreter = UndefinedOr.map(UvWorkspace.python(range), (lowest) => `cp${lowest.replace('.', '')}`);
        this.id = workspace.id;
        this.stale = stale;
        this.members = members.map(({ id, name, path }) => ({ id, name, root: folder(path) }));
        this.distributions = new Map(Record.toEntries(resolution).filter(([, { kind }]) => kind === 'package'));
        this.locals = Record.fromEntries([...this.distributions].flatMap(([id, { source }]) => Array.fromNullishOr(source?.editable ?? source?.virtual ?? source?.directory).map((at) => [id, folder(at)] as const)));
        this.reach = closure(edges);
        this.declared = closure(edges.filter(({ source }) => source in this.locals || !this.distributions.has(source)));
    }

    // --- [SELECTION]

    dependencies(id: string): readonly string[] {
        return this.#resolution[id]?.dependencies.map(Struct.get('id')) ?? [];
    }

    extras(id: string): readonly string[] {
        return [id, ...(this.#resolution[id]?.optional_dependencies.map(Struct.get('id')) ?? [])];
    }

    groups(id: string): (typeof Variants)['Type'] {
        return this.#resolution[id]?.dependency_groups ?? [];
    }

    localDependencies(root: string): readonly string[] {
        const ids = this.members.filter((member) => member.root === root).map(Struct.get('id'));
        return Array.dedupe([...this.reach(ids)].flatMap((id) => (this.distributions.get(id)?.source?.virtual === undefined ? Array.fromNullishOr(this.locals[id]) : [])).filter((at) => at !== root)).toSorted();
    }

    installed(ids: Iterable<string>): { readonly names: readonly string[]; readonly compiled: boolean } {
        const found = [...this.#active(ids)].flatMap((id) => Array.fromNullishOr(this.distributions.get(id))).filter(({ source }) => source?.virtual === undefined);
        return {
            names: Array.dedupe(found.flatMap(({ name }) => Array.fromNullishOr(name))).toSorted(),
            compiled: found.some(
                ({ sdist, wheels }) =>
                    sdist !== undefined &&
                    !wheels.some(({ filename }) => {
                        const { python = '', abi = '', system = '' } = WHEEL_TAGS.exec(filename)?.groups ?? {};
                        return (system === 'any' || system.includes(WHEEL_SYSTEMS[platform] ?? platform)) && (abi === 'none' ? python : abi).split('.').some((tag) => tag === 'py3' || tag === 'abi3' || tag === this.#interpreter);
                    }),
            ),
        };
    }

    // --- [MARKERS]

    static readonly systems = (marker = ''): readonly string[] => Array.dedupe([...marker.matchAll(SYSTEMS)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['system'])));

    static readonly python = (range: string | undefined): string | undefined =>
        Option.fromUndefinedOr(range).pipe(
            Option.flatMapNullishOr((spec) => {
                const bounds = [...spec.matchAll(CLAUSES)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['version'])).flatMap((bound) => [bound, ...Array.fromNullishOr(inc(bound, 'patch')), ...Array.fromNullishOr(inc(bound, 'minor'))]);
                return minSatisfying(bounds, spec);
            }),
            Option.map((lowest) => `${major(lowest)}.${minor(lowest)}`),
            Option.getOrUndefined,
        );

    // --- [READING]

    static readonly read = ({ nxJsonConfiguration, workspaceRoot }: Pick<CreateNodesContext, 'nxJsonConfiguration' | 'workspaceRoot'>, root: string) => UvWorkspace.#graphs.getOrInsertComputed(nxJsonConfiguration, () => new Map()).getOrInsertComputed(join(workspaceRoot, root), () => resolved(workspaceRoot, root));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolved = (workspaceRoot: string, root: string) => {
    const lock = posix.join(root, LOCK);
    const folder = join(workspaceRoot, root);
    return run(METADATA, { cwd: folder, env: { UV_PROJECT_ENVIRONMENT: posix.join(LOCK, 'environment') } }).pipe(
        Effect.flatMap(({ stdout }) => NxWorkspace.decode(Metadata, lock)(stdout)),
        Effect.map((metadata) => new UvWorkspace(root, metadata)),
        Effect.catchIf(
            (error) => Predicate.isTagged(error, 'ExitError') && error.reason._tag === 'Exited' && error.reason.code === REFUSED,
            ({ message }) => Effect.succeed(new UvWorkspace(root, { members: [], workspace: { path: folder, id: root }, resolution: {} }, message)),
        ),
        Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [lock] }, lock)),
        Effect.cached,
        Effect.runSync,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { UvWorkspace };
