import { join, posix } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments, type Tree } from '@nx/devkit';
import { updateLocks } from '@rasm/nx/update-locks';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Cause, Effect, Option, Predicate, Record, Result, Schema, SemVer, SemVerRange, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { FetchHttpClient } from 'effect/http';
import { readReleases } from '#/registry';

// --- [TYPES] ---------------------------------------------------------------------------

type DependencyTable = 'dependencies' | 'dev-dependencies' | 'build-dependencies';

interface ManifestEdit {
    readonly file: string;
    readonly text: string;
    readonly raw: Record.ReadonlyRecord<string, unknown>;
    readonly field: readonly string[];
    readonly value: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'Cargo.toml';
const DEPENDENCY_TABLES: readonly DependencyTable[] = ['dependencies', 'dev-dependencies', 'build-dependencies'];

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        workspace: Schema.optionalKey(Schema.NonEmptyString),
        registry: Schema.optionalKey(Schema.NonEmptyString),
    }),
) {}

const DependencyRow = Schema.Union([
    Schema.String,
    Schema.Struct({
        version: Schema.optionalKey(Schema.String),
        workspace: Schema.optionalKey(Schema.Boolean),
        path: Schema.optionalKey(Schema.String),
        optional: Schema.optionalKey(Schema.Boolean),
    }),
]);

const Dependencies = Schema.optionalKey(Schema.Record(Schema.String, DependencyRow));

const DependencyTablesFields = Struct.Record(DEPENDENCY_TABLES, Dependencies);

class DependencyTables extends Schema.Opaque<DependencyTables>()(Schema.Struct(DependencyTablesFields)) {}

const Manifest = Schema.Struct({
    ...DependencyTablesFields,
    package: Schema.optionalKey(
        Schema.Struct({
            name: Schema.String,
            version: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ workspace: Schema.Literal(true) })])),
        }),
    ),
    target: Schema.optionalKey(Schema.Record(Schema.String, DependencyTables)),
    workspace: Schema.optionalKey(
        Schema.Struct({
            ...DependencyTablesFields,
            package: Schema.optionalKey(Schema.Struct({ version: Schema.optionalKey(Schema.String) })),
        }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const dependencyKind = (table: DependencyTable, optional: boolean): versionActions['DependencyCollection'] => {
    const required = table === 'dev-dependencies' ? 'devDependencies' : 'dependencies';
    return optional ? 'optionalDependencies' : required;
};

const normalizeComparator = (raw: string): string => {
    const trimmed = raw.trim();
    const groups = /^(?<op>>=|<=|>|<|=|\^|~)\s*(?<rest>.+)$/u.exec(trimmed)?.groups;
    const fallback = trimmed === '*' || /[*xX]/u.test(trimmed) ? trimmed : `^${trimmed}`;
    return groups === undefined ? fallback : `${groups['op'] ?? ''}${groups['rest'] ?? ''}`;
};

const isExactRequirement = (requirement: string): boolean => {
    const parts = requirement.split(',');
    const version = parts.length === 1 ? /^=\s*(?<version>.+)$/u.exec(parts[0]?.trim() ?? '')?.groups?.['version'] : undefined;
    return version !== undefined && Result.isSuccess(SemVer.parse(version));
};

const readManifest = Effect.fnUntraced(function* (tree: Tree, file: string, root: string) {
    const text = yield* versionActions.readText(tree, file);
    const raw = yield* Effect.fromResult(Toml.parse(text));
    const { package: crate, workspace, target, ...tables } = yield* Schema.decodeEffect(Manifest)(raw);
    const collectRows = (scope: readonly string[], kinds: DependencyTables) =>
        DEPENDENCY_TABLES.flatMap((table) =>
            Record.collect(kinds[table] ?? {}, (key, row) =>
                Predicate.isString(row) || (row.path ?? row.workspace) === undefined
                    ? []
                    : [
                          {
                              file,
                              text,
                              raw,
                              key,
                              at: [...scope, table],
                              kind: dependencyKind(table, row.optional === true),
                              field: [...scope, table, key, 'version'],
                              current: row.version,
                              inherited: row.workspace === true,
                              root: posix.dirname(joinPathFragments(root, row.path ?? '', MANIFEST)),
                          },
                      ],
            ).flat(),
        );
    return {
        file,
        text,
        raw,
        crate,
        shared: workspace?.package?.version,
        catalog: collectRows(['workspace'], workspace ?? {}),
        required: [...collectRows([], tables), ...Record.collect(target ?? {}, (platform, kinds) => collectRows(['target', platform], kinds)).flat()],
    };
});

const setField = (value: Record.ReadonlyRecord<string, unknown>, path: readonly string[], next: unknown): Record.ReadonlyRecord<string, unknown> =>
    Array.matchLeft(path, {
        onEmpty: () => value,
        onNonEmpty: (key, rest) => ({
            ...value,
            [key]: Array.isReadonlyArrayEmpty(rest) ? next : setField(Record.get(value, key).pipe(Option.filter(Predicate.isObject), Option.getOrElse(Record.empty)), rest, next),
        }),
    });

const writePatched = (tree: Tree, edits: readonly ManifestEdit[]) =>
    Record.collect(Array.groupBy(edits, Struct.get('file')), (file, group) => {
        const { text, raw } = Array.headNonEmpty(group);
        const content = patch(
            text,
            group.reduce((held, edit) => setField(held, edit.field, edit.value), raw),
        );
        const write = () => {
            tree.write(file, content);
            return [`Updated ${file}`];
        };
        return tree.read(file, 'utf-8') === content ? Array.empty<string>() : write();
    }).flat();

const readCrate = Effect.fnUntraced(function* (tree: Tree, file: string, root: string, { workspace = file, registry }: Options) {
    const own = yield* readManifest(tree, file, root);
    const shared = workspace === file ? own : yield* readManifest(tree, workspace, posix.dirname(workspace));
    const version = own.crate?.version ?? '0.0.0';
    return {
        registry,
        name: own.crate?.name,
        version: Predicate.isString(version) ? { ...own, field: ['package', 'version'], current: version, inherited: false } : { ...shared, field: ['workspace', 'package', 'version'], current: shared.shared ?? '0.0.0', inherited: true },
        required: own.required.flatMap((row) => (row.inherited ? shared.catalog.filter(({ key }) => key === row.key).map((held) => ({ ...held, at: row.at, kind: row.kind })) : [row])),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const RustVersionActions: versionActions['Class'] = versionActions({
    manifests: [MANIFEST],
    options: Options,
    validate: Effect.fnUntraced(function* ({ actions, tree, root, options, manifestPath }) {
        const file = manifestPath(MANIFEST);
        const { version } = yield* readCrate(tree, file, root, options);
        yield* version.inherited && actions.releaseGroup.projectsRelationship === 'independent' ? Effect.fail(new Cause.UnknownError(file, `${file}: version inherited from ${version.file}, ${actions.projectGraphNode.name} needs a fixed release group, ${actions.releaseGroup.name} is independent`)) : Effect.void;
    }),
    readSource: ({ tree, root, options, manifestPath }) => readCrate(tree, manifestPath(MANIFEST), root, options).pipe(Effect.map(({ version }) => ({ manifestPath: version.file, currentVersion: version.current }))),
    readRegistry: Effect.fnUntraced(function* ({ tree, root, options, manifestPath }) {
        const { name, registry } = yield* readCrate(tree, manifestPath(MANIFEST), root, options);
        const releases = yield* readReleases(yield* Effect.fromNullishOr(name), { registry, cwd: join(tree.root, root) }).pipe(Effect.provide(FetchHttpClient.layer));
        return Array.findFirst(releases, ({ yanked }) => !yanked).pipe(
            Option.map(({ version }) => ({ currentVersion: SemVer.format(version), logText: `the sparse index of ${registry ?? 'crates.io'}` })),
            Option.getOrNull,
        );
    }),
    readDependencies: ({ actions, tree, root, options, manifestPath }, projectGraph) =>
        readCrate(tree, manifestPath(MANIFEST), root, options).pipe(
            Effect.map(({ required }) => {
                const roots = new Set(required.map(Struct.get('root')));
                return (projectGraph.dependencies[actions.projectGraphNode.name] ?? []).filter(({ target }) => {
                    const node = projectGraph.nodes[target];
                    return node !== undefined && roots.has(node.data.root);
                });
            }),
        ),
    readDependency: ({ tree, root, options, manifestPath }, projectGraph, dependencyProjectName) =>
        readCrate(tree, manifestPath(MANIFEST), root, options).pipe(
            Effect.map(({ required }) => {
                const node = projectGraph.nodes[dependencyProjectName];
                const stated = node === undefined ? undefined : required.find((row) => row.root === node.data.root && row.current !== undefined);
                return { currentVersion: stated?.current ?? null, dependencyCollection: stated?.at.join('.') ?? null };
            }),
        ),
    updateVersion: ({ tree, root, options, manifestPath }, newVersion) => readCrate(tree, manifestPath(MANIFEST), root, options).pipe(Effect.map(({ version }) => writePatched(tree, [{ ...version, value: newVersion }]))),
    updateDependencies: Effect.fnUntraced(function* ({ actions, tree, root, options, manifestPath }, projectGraph, dependenciesToUpdate) {
        const { required } = yield* readCrate(tree, manifestPath(MANIFEST), root, options);
        const preserve = versionActions.preservedDependencyCollections(actions.finalConfigForProject.preserveMatchingDependencyRanges);
        const updatesByRoot = new Map(
            Record.collect(dependenciesToUpdate, (name, value) => {
                const node = projectGraph.nodes[name];
                return node === undefined ? [] : [[node.data.root, value] as const];
            }).flat(),
        );
        const matched = Array.filterMap(required, (row) => {
            const nextValue = updatesByRoot.get(row.root);
            return row.current !== undefined && nextValue !== undefined ? Result.succeed({ row, current: row.current, nextValue }) : Result.failVoid;
        });
        const edits = yield* Effect.forEach(matched, ({ row, current, nextValue }): Effect.Effect<readonly ManifestEdit[], Cause.UnknownError> => {
            const parsed = !preserve.has(row.kind) || isExactRequirement(current) ? Option.none() : Result.getSuccess(Result.all([SemVerRange.parse(current.split(',').map(normalizeComparator).join(' ')), SemVer.parse(nextValue.replace(/^[~^=]\s*/u, ''))]));
            return Option.match(parsed, {
                onNone: () => Effect.succeed([{ ...row, value: nextValue }]),
                onSome: ([parsedRange, parsedVersion]) =>
                    SemVerRange.matches(parsedRange, parsedVersion)
                        ? Effect.succeed([])
                        : Effect.fail(new Cause.UnknownError(row.file, `"preserveMatchingDependencyRanges" is enabled for "${row.kind}" and the new version "${nextValue}" is outside the current range "${current}" for "${row.key}" in manifest "${row.file}". Please update the range before releasing.`)),
            });
        });
        return writePatched(tree, edits.flat());
    }),
});

const afterAllProjectsVersioned = updateLocks('Cargo.lock', ['cargo', 'update', '--workspace']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default RustVersionActions;
