import { basename, join, posix, relative } from 'node:path';
import { escapeGlob, normalizePath, readJsonFile } from '@nx/devkit';
import { globWithWorkspaceContext, type PackageJson } from '@nx/devkit/internal';
import { spawn } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Function, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Ini, Toml } from 'effect/encoding';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';

// --- [TYPES] ---------------------------------------------------------------------------

interface ToolEnvironment {
    readonly group: string | undefined;
    readonly selection: readonly string[];
    readonly projects: string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const PYTEST = { 'pytest.toml': [], '.pytest.toml': [], 'pytest.ini': [], '.pytest.ini': [], [MANIFEST]: ['tool', 'pytest'], 'tox.ini': ['pytest'], 'setup.cfg': ['tool:pytest'] } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Project = Schema.Struct({
    'requires-python': Schema.String,
    classifiers: Schema.Array(Schema.String),
    dynamic: Schema.Array(Schema.String),
    scripts: Schema.Record(Schema.String, Schema.String),
    'entry-points': Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.String)),
}).mapFields(Struct.map(Schema.optionalKey));
const Indexes = Schema.Struct({ name: Schema.String, 'publish-url': Schema.String }).mapFields(Struct.map(Schema.optionalKey)).pipe(Schema.Array);
const Patterns = Schema.Struct({ python_files: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])) });
const Settings = Patterns.mapFields(Struct.assign({ ini_options: Schema.optionalKey(Patterns), pytest: Schema.optionalKey(Patterns) }));
const Links = Schema.Struct({ name: Schema.String, id: Schema.String }).pipe(Schema.Array, Schema.optionalKey);
const Metadata = Schema.fromJsonString(
    Schema.Struct({
        workspace: Schema.Struct({ path: Schema.String, id: Schema.String }),
        members: Schema.Array(Schema.Struct({ name: Schema.String, path: Schema.String, id: Schema.String })),
        resolution: Schema.Record(
            Schema.String,
            Schema.Struct({
                name: Schema.optionalKey(Schema.String),
                version: Schema.optionalKey(Schema.String),
                source: Schema.Struct({ editable: Schema.String, virtual: Schema.String, directory: Schema.String, path: Schema.String }).mapFields(Struct.map(Schema.optionalKey)).pipe(Schema.optionalKey),
                dependencies: Schema.Array(Schema.Struct({ id: Schema.String })),
                dependency_groups: Links,
                optional_dependencies: Links,
            }),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readWorkspace = Effect.fnUntraced(function* (workspaceRoot: string, lock: string) {
    const fs = yield* FileSystem.FileSystem;
    const uv = ['uv', '--color', 'never', 'workspace'] as const;
    const cwd = join(workspaceRoot, posix.dirname(lock));
    const reply = yield* Effect.result(spawn([...uv, 'metadata', '--frozen', '--preview-features', 'workspace-metadata', '--output-version', 'preview', '--quiet'], { cwd, env: { UV_PROJECT_ENVIRONMENT: posix.join(posix.basename(lock), 'environment') } }));
    const metadata = yield* Result.match(reply, {
        onSuccess: Schema.decodeEffect(Metadata),
        onFailure: (refusal) =>
            Effect.mapBoth(Effect.all([spawn([...uv, 'list'], { cwd }), spawn([...uv, 'list', '--paths'], { cwd })], { concurrency: 'unbounded' }), {
                onFailure: () => refusal,
                onSuccess: ([names, paths]): typeof Metadata.Type => ({ workspace: { path: cwd, id: cwd }, members: Array.zipWith(String.linesIterator(names), String.linesIterator(paths), (name, path) => ({ name, path, id: name })), resolution: {} }),
            }),
    });
    const { resolution } = metadata;
    const locate = (at: string) => normalizePath(relative(workspaceRoot, at)) || '.';
    const root = locate(metadata.workspace.path);
    const members = metadata.members.map(({ name, id, path }) => ({ name, id, root: locate(path) }));
    const title = Option.flatMapNullishOr(Option.liftThrowable(readJsonFile<Partial<PackageJson>>)(join(workspaceRoot, root, 'package.json')), ({ name }) => name);
    const projects = members.some((member) => member.root === root) ? members : [...members, { name: Option.getOrElse(title, () => basename(metadata.workspace.path)), id: metadata.workspace.id, root }];
    const locals = Record.filterMap(resolution, ({ source }) => Result.map(Result.fromNullishOr(source?.editable ?? source?.virtual ?? source?.directory ?? source?.path, Function.constVoid), locate));
    const folders = Array.dedupe([...projects.map((member) => member.root), ...Record.values(locals)].flatMap((at) => ancestorDirectories(posix.join(at, MANIFEST))));
    const sources = [lock, posix.join(root, 'package.json'), ...Array.cartesianWith(folders, Record.keys(PYTEST), posix.join), ...projects.map((member) => posix.join(member.root, '__init__.py'))].map(escapeGlob);
    const files = yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, sources));
    const tables = new Map(
        yield* Effect.validate(
            files.filter((at) => posix.basename(at) in PYTEST),
            (at) => Effect.flatMap(fs.readFileString(join(workspaceRoot, at)), (text) => (posix.extname(at) === '.toml' ? Effect.fromResult(Toml.parse(text)) : Effect.succeed(Ini.parse(text)))).pipe(Effect.mapBoth({ onFailure: ({ message }) => `${at}: ${message}`, onSuccess: (table) => [at, table] as const })),
            { concurrency: 'unbounded' },
        ).pipe(Effect.mapError((errors) => new Cause.UnknownError(errors, `${lock}: ${errors.join('; ')}`))),
    );
    const read = (file: string, keys: readonly string[]) => keys.reduce<unknown>((table, key) => (Predicate.hasProperty(table, key) ? table[key] : undefined), tables.get(file));
    const project = (id: string) => Option.flatMap(Record.get(locals, id), (at) => Schema.decodeUnknownOption(Project)(read(posix.join(at, MANIFEST), ['project']))).pipe(Option.getOrUndefined);
    const dependencies = (id: string) => (resolution[id]?.dependencies ?? []).map(Struct.get('id'));
    const extras = (id: string) => [id, ...(resolution[id]?.optional_dependencies ?? []).map(Struct.get('id'))];
    const names = (ids: Iterable<string>) => Array.dedupe(Array.fromIterable(ids).flatMap((id) => (id in locals ? Array.fromNullishOr(resolution[id]?.name) : []))).toSorted();
    const reach = (ids: ReadonlySet<string>): ReadonlySet<string> => {
        const next = ids.union(new Set(Array.fromIterable(ids).flatMap(dependencies)));
        return next.size === ids.size ? ids : reach(next);
    };
    const shared = projects.flatMap((member) => (member.root === root ? (resolution[member.id]?.dependency_groups ?? []) : []));
    return {
        lock,
        root,
        sources,
        index: Option.getOrElse(Schema.decodeUnknownOption(Indexes)(read(posix.join(root, MANIFEST), ['tool', 'uv', 'index'])), Array.empty<(typeof Indexes.Type)[number]>).find((row) => row['publish-url'] !== undefined)?.name,
        leaves: members.map((member) => member.root).filter((at) => !projects.some((other) => other.root !== at && ancestorDirectories(other.root).includes(at))),
        manifests: [...tables.keys()].filter((at) => posix.basename(at) === MANIFEST),
        warnings: Result.isFailure(reply) ? [`no checker, test, or build target from ${lock}, uv lock rewrites it: ${reply.failure.message}`] : [],
        projects: projects.map((member) => {
            const { dependency_groups: own = [], source, version = '*' } = { ...resolution[member.id] };
            const owner = member.root === root;
            const groups = [...own, ...shared];
            const ancestors = ancestorDirectories(posix.join(member.root, MANIFEST));
            const closure = reach(new Set([member.id, ...(owner ? members.map(Struct.get('id')) : [])].flatMap(extras)));
            const settings = Option.getOrUndefined(Array.findFirst(Array.cartesian(ancestors, Record.toEntries(PYTEST)), ([folder, [file, keys]]) => Schema.decodeUnknownOption(Settings)(read(posix.join(folder, file), keys))));
            const patterns = settings?.python_files ?? settings?.ini_options?.python_files ?? settings?.pytest?.python_files ?? ['test_*.py', '*_test.py'];
            return {
                ...member,
                owner,
                distribution: `${member.name.replaceAll('-', '_')}-${version}`,
                packaged: source?.editable !== undefined,
                project: project(member.id),
                blender: read(posix.join(member.root, MANIFEST), ['tool', 'rasm', 'blender']) !== undefined,
                base: files.includes(posix.join(member.root, '__init__.py')) ? posix.dirname(member.root) : member.root,
                tests: Predicate.isString(patterns) ? patterns.split(/\s+/u).filter(String.isNonEmpty) : patterns,
                dependencies: Array.dedupe(
                    extras(member.id)
                        .flatMap(dependencies)
                        .flatMap((id) => Array.fromNullishOr(locals[id])),
                ).filter((at) => at !== member.root),
                locals: names(reach(new Set([member.id]))),
                configuration: (tool: string) => ancestors.map((folder) => posix.join(folder, MANIFEST)).find((file) => read(file, ['tool', tool]) !== undefined),
                environment: (tool: string, groupName?: string): Result.Result<ToolEnvironment, void> => {
                    const providers = new Set(Record.keys(Record.filter(resolution, ({ name }, id) => name === tool && !(id in locals))));
                    const included = !closure.isDisjointFrom(providers);
                    const eligible = groups.filter(({ name }) => (groupName === undefined ? name !== 'bench' : name === groupName));
                    const direct = eligible.values().filter(({ id }) => !providers.isDisjointFrom(new Set(dependencies(id))));
                    const indirect = (included && groupName === undefined ? [] : eligible).values().filter(({ id }) => !reach(new Set([id])).isDisjointFrom(providers));
                    const { value: group } = Iterator.concat(direct, indirect).next();
                    const shadowed = own.some(({ name, id }) => name === group?.name && id !== group.id);
                    const loaded = Array.some<string>((kind) => !kind.endsWith('.plugins') || kind === `${tool}.plugins`);
                    const plugins = (group === undefined ? [] : dependencies(group.id)).filter((id) => Array.match(Record.keys(project(id)?.['entry-points'] ?? {}), { onEmpty: () => true, onNonEmpty: loaded }));
                    return (groupName === undefined && included) || group !== undefined ? Result.succeed({ group: group?.name, selection: owner || shadowed ? ['--all-packages'] : ['--package', member.name], projects: names(plugins).filter((name) => name !== member.name) }) : Result.failVoid;
                },
            };
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MANIFEST, PYTEST, readWorkspace };
