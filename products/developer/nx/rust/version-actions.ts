import { isAbsolute, posix } from 'node:path';
import { TomlDocument } from '@decimalturn/toml-patch';
import { joinPathFragments } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Function, Match, Option, Predicate, Record, Result, Schema, SemVer, SemVerRange, String, Struct, UndefinedOr, flow } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { CargoConfig } from '#/cargo-config';

// --- [VALUES] --------------------------------------------------------------------------

const COLLECTIONS = { dependencies: 'dependencies', 'dev-dependencies': 'devDependencies', 'build-dependencies': 'dependencies' } satisfies Record.ReadonlyRecord<string, versionActions['DependencyCollection']>;

// --- [TYPES] ---------------------------------------------------------------------------

const Requirements = Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ ...Struct.Record(['version', 'path'], Schema.optionalKey(Schema.String)), ...Struct.Record(['workspace', 'optional'], Schema.optionalKey(Schema.Boolean)) })])));
const Tables = Schema.Struct(Record.map(COLLECTIONS, () => Requirements));
const Manifest = Schema.Struct({
    ...Tables.fields,
    package: Schema.optionalKey(Schema.Struct({ name: Schema.String, version: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ workspace: Schema.Literal(true) })])) })),
    target: Schema.optionalKey(Schema.Record(Schema.String, Tables)),
    workspace: Schema.optionalKey(Schema.Struct({ dependencies: Requirements, package: Schema.optionalKey(Schema.Struct({ version: Schema.optionalKey(Schema.String) })) })),
});
const decodeIndexRow = Schema.decodeResult(Schema.fromJsonString(Schema.Struct({ vers: Schema.String, yanked: Schema.Boolean })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const rows = (file: string, scope: readonly string[], tables: typeof Tables.Type) =>
    Record.keys(COLLECTIONS).flatMap((table) =>
        Record.collect(tables[table] ?? {}, (key, req) =>
            Predicate.isString(req) || (req.path ?? req.workspace) === undefined
                ? []
                : [{ file, key, at: [...scope, table], kind: req.optional === true ? ('optionalDependencies' as const) : COLLECTIONS[table], field: [...scope, table, key, 'version'], current: req.version, inherited: req.workspace === true, root: joinPathFragments(posix.dirname(file), req.path ?? '') }],
        ).flat(),
    );

const documentOf = Effect.fnUntraced(function* (file: string, text: string) {
    const document = yield* Effect.try({ try: () => new TomlDocument(text), catch: NxError.from({ _tag: 'Undecodable', files: [file] }, file) });
    const raw: unknown = document.toJsObject;
    const manifest = yield* NxWorkspace.decode<typeof Manifest, unknown>(Manifest, file)(raw);
    return { document, manifest, raw };
});

const setField = (value: unknown, path: readonly string[], next: string): unknown =>
    Array.matchLeft(path, {
        onEmpty: () => next,
        onNonEmpty: (key, rest) => {
            const table = Predicate.isObject(value) ? value : Record.empty<string, unknown>();
            return { ...table, [key]: setField(Record.get(table, key).pipe(Option.getOrUndefined), rest, next) };
        },
    });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const RustVersionActions: versionActions['Class'] = versionActions({
    manifests: ['Cargo.toml'],
    options: Schema.Struct(Struct.Record(['workspace', 'registry'], Schema.optionalKey(Schema.NonEmptyString))),
    decode: Effect.fnUntraced(function* ({ text, file }, { tree, options: { workspace = file } }) {
        const member = yield* documentOf(file, text);
        const own = member.manifest;
        const version = own.package?.version ?? '0.0.0';
        const dependencies = [...rows(file, [], own), ...Record.collect(own.target ?? {}, (platform, tables) => rows(file, ['target', platform], tables)).flat()];
        const inherited = !Predicate.isString(version) || dependencies.some(Struct.get('inherited'));
        const root = inherited && workspace !== file ? yield* documentOf(workspace, yield* versionActions.readText(tree, workspace)) : member;
        const catalog = Map.groupBy(rows(workspace, ['workspace'], root.manifest.workspace ?? {}), Struct.get('key'));
        return {
            name: own.package?.name,
            version: Predicate.isString(version) ? { file, field: ['package', 'version'], current: version, inherited: false } : { file: workspace, field: ['workspace', 'package', 'version'], current: root.manifest.workspace?.package?.version ?? '0.0.0', inherited: true },
            required: dependencies.flatMap((row) => (row.inherited ? (catalog.get(row.key) ?? []).map((held) => ({ ...held, at: row.at, kind: row.kind })) : [row])),
            patch: (edits: readonly { readonly file: string; readonly field: readonly string[]; readonly value: string }[]) =>
                Record.collect(Array.groupBy(edits, Struct.get('file')), (target, group) => {
                    const { document, raw } = target === file ? member : root;
                    document.patch(group.reduce((held, { field, value }) => setField(held, field, value), raw));
                    return { file: target, text: document.toTomlString };
                }),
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
                CargoConfig.load(tree.root, root, (at) => (isAbsolute(at) ? NxWorkspace.read(at) : Effect.succeed(Option.fromNullishOr(tree.read(at, 'utf-8'))))).pipe(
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
    updateVersion: ({ read }, newVersion) => Effect.map(read(), ({ manifest: { patch, version } }) => patch([{ ...version, value: newVersion }])),
    updateDependencies: Effect.fnUntraced(function* ({ actions, read }, { projectGraph, dependenciesToUpdate }) {
        const { manifest } = yield* read();
        const preserve = versionActions.preservedDependencyCollections(actions.finalConfigForProject.preserveMatchingDependencyRanges);
        const updates = manifest.required.flatMap((row) =>
            Option.toArray(Option.all({ current: Option.fromUndefinedOr(row.current), value: Record.findFirst(projectGraph.nodes, ({ data }) => data.root === row.root).pipe(Option.flatMap(([name]) => Record.get(dependenciesToUpdate, name))) })).map((stated) => ({ ...row, ...stated })),
        );
        return manifest.patch(
            yield* Effect.filter(updates, ({ current, value, kind, key, file }) => {
                const requirement = current
                    .split(',')
                    .map((clause) => clause.replaceAll(/\s/gv, '').replace(/^(?=\d[^*x]*$)/iv, '^'))
                    .join(' ');
                const parsed = Result.getSuccess(Result.all([SemVerRange.parse(requirement), SemVer.parse(value.replace(/^[<=>^~]+\s*/v, ''))]));
                return parsed.pipe(
                    Option.filter(([range]) => preserve.has(kind) && range.pipe(SemVerRange.format, SemVer.parse, Result.isFailure)),
                    Option.match({
                        onNone: () => Effect.succeed(true),
                        onSome: ([range, version]) =>
                            SemVerRange.matches(range, version)
                                ? Effect.succeed(false)
                                : Effect.fail(new Cause.UnknownError(current, `"preserveMatchingDependencyRanges" is enabled for "${kind}" and the new version "${value}" is outside the current range "${current}" for "${key}" in manifest "${file}". Please update the range before releasing.`)),
                    }),
                );
            }),
        );
    }),
});

const afterAllProjectsVersioned = versionActions.updateLocks('Cargo.lock', ['cargo', 'update', '--workspace']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default RustVersionActions;
