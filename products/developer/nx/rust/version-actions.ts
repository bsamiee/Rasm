import { join, posix } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments, type Tree } from '@nx/devkit';
import { versionActions } from '@rasm/nx/release/version-actions';
import { Array, Cause, Effect, Option, Predicate, Record, Result, Schema, SemVer, SemVerRange, Struct, flow } from 'effect';
import { Toml } from 'effect/encoding';
import { readReleases } from '#/read-releases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLLECTIONS = { dependencies: 'dependencies', 'dev-dependencies': 'devDependencies', 'build-dependencies': 'dependencies' } satisfies Record.ReadonlyRecord<string, versionActions['DependencyCollection']>;

// --- [MODELS] --------------------------------------------------------------------------

const Requirements = Schema.optionalKey(
    Schema.Record(
        Schema.String,
        Schema.Union([
            Schema.String,
            Schema.Struct({
                version: Schema.optionalKey(Schema.String),
                workspace: Schema.optionalKey(Schema.Boolean),
                path: Schema.optionalKey(Schema.String),
                optional: Schema.optionalKey(Schema.Boolean),
            }),
        ]),
    ),
);

class Tables extends Schema.Opaque<Tables>()(Schema.Struct(Record.map(COLLECTIONS, () => Requirements))) {}

const Manifest = Schema.Struct({
    ...Tables.fields,
    package: Schema.optionalKey(
        Schema.Struct({
            name: Schema.String,
            version: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ workspace: Schema.Literal(true) })])),
        }),
    ),
    target: Schema.optionalKey(Schema.Record(Schema.String, Tables)),
    workspace: Schema.optionalKey(
        Schema.Struct({
            dependencies: Requirements,
            package: Schema.optionalKey(Schema.Struct({ version: Schema.optionalKey(Schema.String) })),
        }),
    ),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const rows = (file: string, scope: readonly string[], tables: Tables) =>
    Array.flatMap(Record.keys(COLLECTIONS), (table) =>
        Record.collect(tables[table] ?? {}, (key, requirement) =>
            Predicate.isString(requirement) || (requirement.path ?? requirement.workspace) === undefined
                ? []
                : [
                      {
                          file,
                          key,
                          at: [...scope, table],
                          kind: requirement.optional === true ? ('optionalDependencies' as const) : COLLECTIONS[table],
                          field: [...scope, table, key, 'version'],
                          current: requirement.version,
                          inherited: requirement.workspace === true,
                          root: joinPathFragments(posix.dirname(file), requirement.path ?? ''),
                      },
                  ],
        ).flat(),
    );

const setField = (value: Record.ReadonlyRecord<string, unknown>, path: readonly string[], next: unknown): Record.ReadonlyRecord<string, unknown> =>
    Array.matchLeft(path, {
        onEmpty: () => value,
        onNonEmpty: (key, rest) => ({
            ...value,
            [key]: Array.isReadonlyArrayEmpty(rest) ? next : setField(Record.get(value, key).pipe(Option.filter(Predicate.isObject), Option.getOrElse(Record.empty)), rest, next),
        }),
    });

const writePatched = (tree: Tree, edits: readonly { readonly file: string; readonly field: readonly string[]; readonly value: string }[]) =>
    Effect.forEach(
        Record.toEntries(Array.groupBy(edits, Struct.get('file'))),
        Effect.fnUntraced(function* ([file, group]) {
            const text = yield* versionActions.readText(tree, file);
            const content = patch(
                text,
                group.reduce((held, { field, value }) => setField(held, field, value), yield* Effect.fromResult(Toml.parse(text))),
            );
            return yield* Effect.when(Effect.sync(() => tree.write(file, content)).pipe(Effect.as(`Updated ${file}`)), Effect.succeed(content !== text));
        }),
    ).pipe(Effect.map(Array.getSomes));

// --- [COMPOSITION] ---------------------------------------------------------------------

const RustVersionActions: versionActions['Class'] = versionActions({
    manifests: ['Cargo.toml'],
    options: Schema.Struct({ workspace: Schema.optionalKey(Schema.NonEmptyString), registry: Schema.optionalKey(Schema.NonEmptyString) }),
    decode: Effect.fnUntraced(function* ({ text, file }, { tree, options: { workspace = file } }) {
        const { own, shared } = yield* Effect.all(Record.map({ own: Effect.succeed(text), shared: versionActions.readText(tree, workspace) }, (held) => held.pipe(Effect.flatMap(flow(Toml.parse, Effect.fromResult)), Effect.flatMap(Schema.decodeEffect(Manifest)))));
        const catalog = rows(workspace, ['workspace'], shared.workspace ?? {});
        const version = own.package?.version ?? '0.0.0';
        return {
            name: own.package?.name,
            version: Predicate.isString(version) ? { file, field: ['package', 'version'], current: version, inherited: false } : { file: workspace, field: ['workspace', 'package', 'version'], current: shared.workspace?.package?.version ?? '0.0.0', inherited: true },
            required: [...rows(file, [], own), ...Record.collect(own.target ?? {}, (platform, tables) => rows(file, ['target', platform], tables)).flat()].flatMap((row) => (row.inherited ? catalog.filter(({ key }) => key === row.key).map((held) => ({ ...held, at: row.at, kind: row.kind })) : [row])),
        };
    }),
})({
    validate: ({ actions, read }) =>
        read().pipe(
            Effect.filterOrFail(
                ({ manifest: { version } }) => !version.inherited || actions.releaseGroup.projectsRelationship !== 'independent',
                ({ file, manifest: { version } }) => new Cause.UnknownError(version, `${file}: version inherited from ${version.file}, ${actions.projectGraphNode.name} needs a fixed release group, ${actions.releaseGroup.name} is independent`),
            ),
            Effect.asVoid,
        ),
    readSource: ({ read }) => Effect.map(read(), ({ manifest: { version } }) => ({ manifestPath: version.file, currentVersion: version.current })),
    readRegistry: ({ tree, root, options, read }) =>
        read().pipe(
            Effect.flatMap(({ manifest: { name } }) => Effect.fromNullishOr(name)),
            Effect.flatMap((name) => readReleases(name, { registry: options.registry, cwd: join(tree.root, root) })),
            Effect.map(
                flow(
                    Array.findFirst(({ yanked }) => !yanked),
                    Option.map(({ version }) => ({ currentVersion: SemVer.format(version), logText: `the sparse index of ${options.registry ?? 'crates.io'}` })),
                    Option.getOrNull,
                ),
            ),
        ),
    readDependencies: ({ actions, read }, projectGraph) => Effect.map(read(), ({ manifest: { required } }) => (projectGraph.dependencies[actions.projectGraphNode.name] ?? []).filter(({ target }) => required.some(({ root }) => root === projectGraph.nodes[target]?.data.root))),
    readDependency: ({ read }, projectGraph, dependencyProjectName) =>
        Effect.map(read(), ({ manifest: { required } }) => {
            const stated = required.find((row) => row.current !== undefined && row.root === projectGraph.nodes[dependencyProjectName]?.data.root);
            return { currentVersion: stated?.current ?? null, dependencyCollection: stated?.at.join('.') ?? null };
        }),
    updateVersion: ({ tree, read }, newVersion) => Effect.flatMap(read(), ({ manifest: { version } }) => writePatched(tree, [{ ...version, value: newVersion }])),
    updateDependencies: Effect.fnUntraced(function* ({ actions, tree, read }, { projectGraph, dependenciesToUpdate }) {
        const { manifest } = yield* read();
        const preserve = versionActions.preservedDependencyCollections(actions.finalConfigForProject.preserveMatchingDependencyRanges);
        const updates = manifest.required.flatMap((row) =>
            Option.toArray(Option.all({ current: Option.fromUndefinedOr(row.current), value: Record.findFirst(projectGraph.nodes, ({ data }) => data.root === row.root).pipe(Option.flatMap(([name]) => Record.get(dependenciesToUpdate, name))) })).map((stated) => ({ ...row, ...stated })),
        );
        const edits = yield* Effect.filter(updates, (row) =>
            Result.all([
                SemVerRange.parse(
                    row.current
                        .split(',')
                        .map((comparator) => comparator.trim().replace(/^(?=[\d*])/u, '^'))
                        .join(' '),
                ),
                SemVer.parse(row.value.replace(/^[~^=]\s*/u, '')),
            ]).pipe(
                Result.getSuccess,
                Option.filter(([range]) => preserve.has(row.kind) && range.pipe(SemVerRange.format, SemVer.parse, Result.isFailure)),
                Option.match({
                    onNone: () => Effect.succeed(true),
                    onSome: ([range, version]) =>
                        Effect.filterOrFail(
                            Effect.succeed(false),
                            () => SemVerRange.matches(range, version),
                            () => new Cause.UnknownError(row, `"preserveMatchingDependencyRanges" is enabled for "${row.kind}" and the new version "${row.value}" is outside the current range "${row.current}" for "${row.key}" in manifest "${row.file}". Please update the range before releasing.`),
                        ),
                }),
            ),
        );
        return yield* writePatched(tree, edits);
    }),
});

const afterAllProjectsVersioned = versionActions.updateLocks('Cargo.lock', ['cargo', 'update', '--workspace']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default RustVersionActions;
