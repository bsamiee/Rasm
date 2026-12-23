import { join, posix } from 'node:path';
import { platform } from 'node:process';
import type { CreateNodesContext } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { inc, major, minor, minSatisfying, RANGE_PATTERN } from '@renovatebot/pep440';
import { Array, Effect, Function, Option, Predicate, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LOCK = 'uv.lock';
const METADATA = ['uv', '--color', 'never', 'workspace', 'metadata', '--project', '.', '--frozen', '--output-version', 'preview', '--quiet'] as const;
const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');
const SYSTEMS = /sys_platform\s*==\s*["'](?<system>[^"']+)["']/gv;

// --- [TYPES] ---------------------------------------------------------------------------

const Variants = Schema.Struct({ name: Schema.String, id: Schema.String }).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])));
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
            dependencies: Schema.Array(Schema.Struct({ id: Schema.String, marker: Schema.optionalKey(Schema.String) })),
            optional_dependencies: Variants,
            dependency_groups: Variants,
            sdist: Schema.optionalKey(Schema.Unknown),
            wheels: Schema.Struct({ filename: Schema.String }).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
        }),
    ),
}).pipe(Schema.fromJsonString);

class UvWorkspace {
    static readonly #graphs = new WeakMap<object, Map<string, ReturnType<typeof resolved>>>();
    readonly #active: (ids: Iterable<string>) => ReadonlySet<string>;
    readonly id: string;
    readonly stale: string | undefined;
    readonly members: readonly { readonly id: string; readonly name: string; readonly root: string }[];
    readonly resolution: (typeof Metadata.Type)['resolution'];
    readonly locals: Record.ReadonlyRecord<string, string>;
    readonly reach: (ids: Iterable<string>) => ReadonlySet<string>;
    readonly declared: (ids: Iterable<string>) => ReadonlySet<string>;

    constructor(root: string, { members, workspace, resolution }: typeof Metadata.Type, stale?: string) {
        const folder = (at: string) => NxWorkspace.normalizeRoot(posix.join(root, NxWorkspace.relativize(workspace.path, at)));
        const locals = Record.getSomes(Record.map(resolution, ({ source }) => Option.map(Option.fromNullishOr(source?.editable ?? source?.virtual ?? source?.directory), folder)));
        const closure = (follows: (source: string, marker: string | undefined) => boolean) => {
            const { reach } = Reach(
                Record.keys(resolution),
                Record.toEntries(resolution).flatMap(([source, { dependencies }]) => dependencies.filter(({ marker }) => follows(source, marker)).map(({ id }) => [source, id] as const)),
            );
            return (ids: Iterable<string>) => new Set([...ids, ...reach(ids)]);
        };
        this.id = workspace.id;
        this.stale = stale;
        this.members = members.map(({ id, name, path }) => ({ id, name, root: folder(path) }));
        this.resolution = resolution;
        this.locals = locals;
        this.reach = closure(Function.constTrue);
        this.declared = closure((source) => source in locals || resolution[source]?.kind !== 'package');
        this.#active = closure((_, marker) => Array.match(UvWorkspace.systems(marker), { onEmpty: Function.constTrue, onNonEmpty: (systems) => systems.includes(platform) }));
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
        const reached = [...this.reach(this.members.filter((member) => member.root === root).map(Struct.get('id')))];
        return Array.dedupe(reached.flatMap((id) => (this.resolution[id]?.source?.virtual === undefined ? Array.fromNullishOr(this.locals[id]) : [])).filter((at) => at !== root)).toSorted();
    }

    installed(ids: Iterable<string>): { readonly names: readonly string[]; readonly compiled: boolean } {
        const found = [...this.#active(ids)].flatMap((id) => Array.fromNullishOr(this.resolution[id])).filter(({ source }) => source?.virtual === undefined);
        return {
            names: Array.dedupe(found.flatMap(({ name }) => Array.fromNullishOr(name))).toSorted(),
            compiled: found.some(({ sdist, wheels }) => sdist !== undefined && !wheels.some(({ filename }) => filename.endsWith('-any.whl') || Option.exists(NxWorkspace.platform(filename.slice(filename.lastIndexOf('-'))), (system) => system === platform))),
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
            (error) => Predicate.isTagged(error, 'ExitError') && error.reason._tag === 'Exited' && error.reason.code === 1,
            ({ message }) => Effect.succeed(new UvWorkspace(root, { members: [], workspace: { path: folder, id: root }, resolution: {} }, message)),
        ),
        Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [lock] }, lock)),
        Effect.cached,
        Effect.runSync,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { UvWorkspace };
