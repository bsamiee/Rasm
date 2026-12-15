import { posix } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments, type Tree } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Function, Match, Option, Predicate, Record, Result, Schema, SemVer, SemVerRange, String, Struct, UndefinedOr, flow } from 'effect';
import { Toml } from 'effect/encoding';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { CargoConfig } from '#/cargo-config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COLLECTIONS = { dependencies: 'dependencies', 'dev-dependencies': 'devDependencies', 'build-dependencies': 'dependencies' } satisfies Record.ReadonlyRecord<string, versionActions['DependencyCollection']>;

// --- [MODELS] --------------------------------------------------------------------------

const Requirements = Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ ...Struct.Record(['version', 'path'], Schema.optionalKey(Schema.String)), ...Struct.Record(['workspace', 'optional'], Schema.optionalKey(Schema.Boolean)) })])));
class Tables extends Schema.Opaque<Tables>()(Schema.Struct(Record.map(COLLECTIONS, () => Requirements))) {}
const Manifest = Schema.Struct({
    ...Tables.fields,
    package: Schema.optionalKey(Schema.Struct({ name: Schema.String, version: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ workspace: Schema.Literal(true) })])) })),
    target: Schema.optionalKey(Schema.Record(Schema.String, Tables)),
    workspace: Schema.optionalKey(Schema.Struct({ dependencies: Requirements, package: Schema.optionalKey(Schema.Struct({ version: Schema.optionalKey(Schema.String) })) })),
});
const decodeIndexRow = Schema.decodeResult(Schema.fromJsonString(Schema.Struct({ vers: Schema.String, yanked: Schema.Boolean })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const rows = (file: string, scope: readonly string[], tables: Tables) =>
    Record.keys(COLLECTIONS).flatMap((table) =>
        Record.collect(tables[table] ?? {}, (key, req) =>
            Predicate.isString(req) || (req.path ?? req.workspace) === undefined
                ? []
                : [{ file, key, at: [...scope, table], kind: req.optional === true ? ('optionalDependencies' as const) : COLLECTIONS[table], field: [...scope, table, key, 'version'], current: req.version, inherited: req.workspace === true, root: joinPathFragments(posix.dirname(file), req.path ?? '') }],
        ).flat(),
    );

const setField = (value: Record.ReadonlyRecord<string, unknown>, path: readonly string[], next: unknown): Record.ReadonlyRecord<string, unknown> =>
    Array.matchLeft(path, { onEmpty: () => value, onNonEmpty: (key, rest) => ({ ...value, [key]: Array.isReadonlyArrayEmpty(rest) ? next : setField(Record.get(value, key).pipe(Option.filter(Predicate.isObject), Option.getOrElse(Record.empty)), rest, next) }) });

const patched = (tree: Tree, edits: readonly { readonly file: string; readonly field: readonly string[]; readonly value: string }[]) => {
    const patchFile = Effect.fnUntraced(function* ([file, group]: readonly [string, readonly { readonly field: readonly string[]; readonly value: string }[]]) {
        const text = yield* versionActions.readText(tree, file);
        const updated = group.reduce((held, { field, value }) => setField(held, field, value), yield* Effect.fromResult(Toml.parse(text)));
        return { file, text: patch(text, updated) };
    });
    return Effect.forEach(Record.toEntries(Array.groupBy(edits, Struct.get('file'))), patchFile);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const RustVersionActions: versionActions['Class'] = versionActions({
    manifests: ['Cargo.toml'],
    options: Schema.Struct(Struct.Record(['workspace', 'registry'], Schema.optionalKey(Schema.NonEmptyString))),
    decode: Effect.fnUntraced(function* ({ text, file }, { tree, options: { workspace = file } }) {
        const [own, shared] = yield* Effect.all([NxWorkspace.decode(Manifest, file, { parse: Toml.parse })(text), Effect.flatMap(versionActions.readText(tree, workspace), NxWorkspace.decode(Manifest, workspace, { parse: Toml.parse }))]);
        const catalog = rows(workspace, ['workspace'], shared.workspace ?? {});
        const version = own.package?.version ?? '0.0.0';
        return {
            name: own.package?.name,
            version: Predicate.isString(version) ? { file, field: ['package', 'version'], current: version, inherited: false } : { file: workspace, field: ['workspace', 'package', 'version'], current: shared.workspace?.package?.version ?? '0.0.0', inherited: true },
            required: [...rows(file, [], own), ...Record.collect(own.target ?? {}, (platform, tables) => rows(file, ['target', platform], tables)).flat()].flatMap((row) => (row.inherited ? catalog.flatMap((held) => (held.key === row.key ? [{ ...held, at: row.at, kind: row.kind }] : [])) : [row])),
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
    readRegistry: Effect.fnUntraced(function* ({ tree, root, options, read }) {
        const crateName = yield* Effect.fromNullishOr((yield* read()).manifest.name);
        const index = yield* UndefinedOr.match(options.registry, {
            onUndefined: () => Effect.succeed(new URL('https://index.crates.io/')),
            onDefined: (registry) =>
                CargoConfig.load(tree.root, root, (at) => Effect.succeed(Option.fromNullishOr(tree.read(at, 'utf-8')))).pipe(
                    Effect.flatMap((config) => Effect.fromOption(config.registryIndex(registry), () => NxError.of({ _tag: 'Missing', expected: `registries.${registry}.index` }, root))),
                    Effect.flatMap(Schema.decodeUnknownEffect(Schema.TemplateLiteralParser(['sparse+', Schema.URLFromString]))),
                    Effect.map(([, url]) => url),
                ),
        });
        const lower = crateName.toLowerCase();
        const shard = Match.value(lower.length).pipe(
            Match.when(
                (length) => length < 3,
                (length) => [`${length}`],
            ),
            Match.when(3, () => ['3', lower.slice(0, 1)]),
            Match.orElse(() => [lower.slice(0, 2), lower.slice(2, 4)]),
        );
        const unlisted = Function.constant(Effect.succeed(''));
        const text = yield* HttpClient.get(new URL(posix.join(index.pathname, ...shard, lower), index)).pipe(Effect.flatMap((response) => HttpClientResponse.matchStatus(response, { 404: unlisted, 410: unlisted, 451: unlisted, orElse: flow(HttpClientResponse.filterStatusOk, Effect.flatMap(Struct.get('text'))) })));
        const versions = Array.filterMap(String.split(text, '\n'), (row) => Result.flatMap(decodeIndexRow(row), ({ vers, yanked }) => (yanked ? Result.failVoid : Result.succeed(vers))));
        return Release.latestSemver(versions, `the sparse index of ${options.registry ?? 'crates.io'}`);
    }),
    readDependencies: ({ actions, read }, projectGraph) => Effect.map(read(), ({ manifest: { required } }) => (projectGraph.dependencies[actions.projectGraphNode.name] ?? []).filter(({ target }) => required.some(({ root }) => root === projectGraph.nodes[target]?.data.root))),
    readDependency: ({ read }, projectGraph, dependencyProjectName) =>
        Effect.map(read(), ({ manifest: { required } }) => {
            const stated = required.find((row) => row.current !== undefined && row.root === projectGraph.nodes[dependencyProjectName]?.data.root);
            return { currentVersion: stated?.current ?? null, dependencyCollection: stated?.at.join('.') ?? null };
        }),
    updateVersion: ({ tree, read }, newVersion) => Effect.flatMap(read(), ({ manifest: { version } }) => patched(tree, [{ ...version, value: newVersion }])),
    updateDependencies: Effect.fnUntraced(function* ({ actions, tree, read }, { projectGraph, dependenciesToUpdate }) {
        const { manifest } = yield* read();
        const preserve = versionActions.preservedDependencyCollections(actions.finalConfigForProject.preserveMatchingDependencyRanges);
        const updates = manifest.required.flatMap((row) =>
            Option.toArray(Option.all({ current: Option.fromUndefinedOr(row.current), value: Record.findFirst(projectGraph.nodes, ({ data }) => data.root === row.root).pipe(Option.flatMap(([name]) => Record.get(dependenciesToUpdate, name))) })).map((stated) => ({ ...row, ...stated })),
        );
        return yield* patched(
            tree,
            yield* Effect.filter(updates, (row) => {
                const rangeText = row.current
                    .split(',')
                    .map((c) => c.trim().replace(/^(?=[\d*])/v, '^'))
                    .join(' ');
                const parsed = Result.getSuccess(Result.all([SemVerRange.parse(rangeText), SemVer.parse(row.value.replace(/^[=^~]\s*/v, ''))]));
                const checked = Option.filter(parsed, ([range]) => preserve.has(row.kind) && range.pipe(SemVerRange.format, SemVer.parse, Result.isFailure));
                const mismatch = new Cause.UnknownError(row, `"preserveMatchingDependencyRanges" is enabled for "${row.kind}" and the new version "${row.value}" is outside the current range "${row.current}" for "${row.key}" in manifest "${row.file}". Please update the range before releasing.`);
                return Option.match(checked, { onNone: () => Effect.succeed(true), onSome: ([range, version]) => (SemVerRange.matches(range, version) ? Effect.succeed(false) : Effect.fail(mismatch)) });
            }),
        );
    }),
});

const afterAllProjectsVersioned = versionActions.updateLocks('Cargo.lock', ['cargo', 'update', '--workspace']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default RustVersionActions;
