import { join, posix } from 'node:path';
import type { CreateNodesContext } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { inc, major, minor, minSatisfying, RANGE_PATTERN, validRange } from '@renovatebot/pep440';
import { Array, Effect, Formatter, Function, Option, Predicate, Record, Schema, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LOCK = 'uv.lock';
const METADATA = ['uv', '--color', 'never', 'workspace', 'metadata', '--project', '.', '--frozen', '--output-version', 'preview', '--quiet'] as const;
const FROZEN_ENV = { UV_LOCKED: 'false', UV_FROZEN: 'true' } as const;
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
            dependencies: Schema.Array(Edge),
            optional_dependencies: Variants,
            dependency_groups: Variants,
            sdist: Schema.optionalKey(Schema.Unknown),
            wheels: Schema.Struct({ filename: Schema.String }).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
        }),
    ),
}).pipe(Schema.fromJsonString);

class UvWorkspace {
    static readonly #graphs = new WeakMap<object, Map<string, ReturnType<typeof resolved>>>();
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
        const closure = (follows: (source: string) => boolean) => {
            const { reach } = Reach(
                Record.keys(resolution),
                Record.toEntries(resolution).flatMap(([source, { dependencies }]) => (follows(source) ? dependencies.map(({ id }) => [source, id] as const) : [])),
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

    installations(folder: string, targets: readonly Target[], python?: string) {
        const selected = targets.length > 0 ? targets : NxWorkspace.Platform.literals.map((platform): Target => ({ platform }));
        const minorVersion = Option.fromUndefinedOr(python).pipe(
            Option.flatMap((spec) => Option.fromUndefinedOr(spec.split('.')[1])),
            Option.filter((part) => /^\d+$/v.test(part)),
            Option.map((part) => Number.parseInt(part, 10)),
            Option.getOrUndefined,
        );
        const cpMinor = (tag: string) => Option.fromNullishOr(CPYTHON_MINOR.exec(tag)?.groups?.['minor']).pipe(Option.map((part) => Number.parseInt(part, 10)));
        const pending = (this.stale === undefined ? selected : [])
            .map(({ platform, arch }) => {
                const arches = arch === undefined ? Struct.keys(ARCHITECTURES) : [arch];
                return {
                    platform,
                    arch,
                    needsBuild: new Set(
                        Record.keys(this.resolution).filter((id) => {
                            const entry = this.resolution[id];
                            return (
                                entry?.sdist !== undefined &&
                                !arches.every((wanted) =>
                                    entry.wheels.some(({ filename }) => {
                                        const parts = (filename.endsWith('.whl') ? filename.slice(0, -4) : filename).split('-');
                                        const pyTags = (parts.at(-3) ?? '').split('.');
                                        const abiTags = (parts.at(-2) ?? '').split('.');
                                        const tags = (parts.at(-1) ?? '').split('.');
                                        const compatible =
                                            (abiTags.includes('none') && pyTags.some((tag) => tag.startsWith('py3') || tag.startsWith('cp3'))) ||
                                            (abiTags.includes('abi3') && pyTags.some((tag) => tag === 'py3' || tag === 'cp3' || Option.exists(cpMinor(tag), (version) => minorVersion === undefined || version <= minorVersion))) ||
                                            abiTags.some((tag) => Option.exists(cpMinor(tag), (version) => minorVersion === undefined || version === minorVersion));
                                        return compatible && tags.some((tag) => tag === 'any' || (!UNSUPPORTED_TAG.test(tag) && Option.contains(NxWorkspace.platform(tag), platform) && ((platform === 'darwin' && tag.endsWith('_universal2')) || Option.contains(NxWorkspace.architecture(tag), wanted))));
                                    }),
                                )
                            );
                        }),
                    ),
                };
            })
            .filter(({ needsBuild }) => needsBuild.size > 0);
        const compiled = Effect.forEach(
            pending,
            ({ platform, arch, needsBuild }) => {
                const triple = arch === undefined ? { darwin: 'macos', linux: 'linux', win32: 'windows' }[platform] : `${ARCHITECTURES[arch]}-${SYSTEMS[platform]}`;
                return run(['uv', 'tree', '--quiet', '--frozen', '--project', '.', '--all-groups', '--format', 'json', '--python-platform', triple, ...Array.fromNullishOr(python).flatMap((version) => ['--python-version', version])], { cwd: folder, env: FROZEN_ENV }).pipe(
                    Effect.flatMap(({ stdout }) => NxWorkspace.decode(Tree, folder)(stdout)),
                    Effect.map(({ resolution }) => {
                        const { reach } = Reach(
                            Record.keys(this.resolution),
                            Record.toEntries(this.resolution).flatMap(([source, entry]) => (resolution[source] ?? entry).dependencies.map(({ id }) => [source, id] as const)),
                        );
                        return { platform, needsBuild, reach };
                    }),
                );
            },
            { concurrency: 'unbounded' },
        );
        return Effect.map(compiled, (systems) => {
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
    // --- [INTERPRETERS]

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

    static readonly read = ({ nxJsonConfiguration, workspaceRoot }: Pick<CreateNodesContext, 'nxJsonConfiguration' | 'workspaceRoot'>, root: string) => UvWorkspace.#graphs.getOrInsertComputed(nxJsonConfiguration, () => new Map()).getOrInsertComputed(join(workspaceRoot, root), () => resolved(workspaceRoot, root));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolved = (workspaceRoot: string, root: string) => {
    const lock = posix.join(root, LOCK);
    const folder = join(workspaceRoot, root);
    return run(METADATA, { cwd: folder, env: { ...FROZEN_ENV, UV_PROJECT_ENVIRONMENT: posix.join(LOCK, 'environment') } }).pipe(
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
