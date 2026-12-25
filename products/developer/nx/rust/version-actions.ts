import { posix } from 'node:path';
import { parse, patch } from '@decimalturn/toml-patch';
import { joinPathFragments } from '@nx/devkit';
import type { PackageJsonDependencySection } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { updateLocks } from '@rasm/nx/release/update-locks';
import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Function, Match, Option, Predicate, Record, Result, Schema, SemVer, SemVerRange, String, Struct, UndefinedOr, flow } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { CargoConfig } from '#/cargo-config';

// --- [VALUES] --------------------------------------------------------------------------

const COLLECTIONS = { dependencies: 'dependencies', 'dev-dependencies': 'devDependencies', 'build-dependencies': 'dependencies' } satisfies Record.ReadonlyRecord<string, PackageJsonDependencySection>;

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

const setField = (value: unknown, path: readonly string[], next: string): unknown =>
    Array.matchLeft(path, {
        onEmpty: () => next,
        onNonEmpty: (key, rest) => {
            const table = Predicate.isObject(value) ? value : Record.empty<string, unknown>();
            return { ...table, [key]: setField(Record.get(table, key).pipe(Option.getOrUndefined), rest, next) };
        },
    });

const readCrate = Effect.fnUntraced(function* <M extends { readonly file: string; readonly text: string; readonly manifest: { readonly document: unknown; readonly stated: typeof Manifest.Type } }, E, R>(
    member: M & { readonly read: (file: string) => Effect.Effect<M, E, R>; readonly options: { readonly workspace?: string } },
) {
    const { file, options, read } = member;
    const own = member.manifest.stated;
    const version = own.package?.version ?? '0.0.0';
    const dependencies = [...rows(file, [], own), ...Record.collect(own.target ?? {}, (platform, tables) => rows(file, ['target', platform], tables)).flat()];
    const root = options.workspace !== undefined && options.workspace !== file && (!Predicate.isString(version) || dependencies.some(Struct.get('inherited'))) ? yield* read(options.workspace) : member;
    const shared = root.manifest.stated.workspace;
    const catalog = Map.groupBy(rows(root.file, ['workspace'], shared ?? {}), Struct.get('key'));
    return {
        version: Predicate.isString(version) ? { file, field: ['package', 'version'], current: version, inherited: false } : { file: root.file, field: ['workspace', 'package', 'version'], current: shared?.package?.version ?? '0.0.0', inherited: true },
        required: dependencies.flatMap((row) => (row.inherited ? (catalog.get(row.key) ?? []).map((held) => ({ ...held, at: row.at, kind: row.kind })) : [row])),
        edit: (edits: readonly { readonly file: string; readonly field: readonly string[]; readonly value: string }[]) =>
            Record.collect(Array.groupBy(edits, Struct.get('file')), (target, group) => {
                const { text, manifest } = target === file ? member : root;
                return {
                    file: target,
                    text: patch(
                        text,
                        group.reduce((held, { field, value }) => setField(held, field, value), manifest.document),
                    ),
                };
            }),
    };
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const RustVersionActions = versionActions({
    manifests: ['Cargo.toml'],
    options: Schema.Struct(Struct.Record(['workspace', 'registry'], Schema.optionalKey(Schema.NonEmptyString))),
    manifest: ({ text, file }) => Effect.try({ try: (): unknown => parse(text), catch: NxError.undecodable(file) }).pipe(Effect.flatMap((document) => Effect.map(NxWorkspace.decode<typeof Manifest, unknown>(Manifest, file)(document), (stated) => ({ document, stated })))),
})({
    validate: (release) => {
        const { projectGraphNode, releaseGroup } = release.actions;
        return Effect.flatMap(release.read(), (member) => readCrate({ ...release, ...member })).pipe(
            Effect.filterOrFail(
                ({ version }) => !version.inherited || releaseGroup.projectsRelationship !== 'independent',
                ({ version }) => new Cause.UnknownError(version, `${projectGraphNode.data.root}: version inherited from ${version.file}, ${projectGraphNode.name} needs a fixed release group, ${releaseGroup.name} is independent`),
            ),
            Effect.asVoid,
        );
    },
    readVersion: (release) => Effect.map(readCrate(release), ({ version }) => ({ manifestPath: version.file, currentVersion: version.current })),
    readRegistry: Effect.fnUntraced(function* ({ tree, root, options, read }) {
        const crateName = yield* Effect.fromNullishOr((yield* read()).manifest.stated.package?.name);
        const index = yield* UndefinedOr.match(options.registry, {
            onUndefined: () => Effect.succeed(new URL('https://index.crates.io/')),
            onDefined: (registry) =>
                CargoConfig.load(tree.root, root).pipe(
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
        return { versions, logText: `the sparse index of ${options.registry ?? 'crates.io'}` };
    }),
    readDependency: (release, graph, name) =>
        Effect.map(
            Effect.flatMap(release.read(), (member) => readCrate({ ...release, ...member })),
            ({ required }) => {
                const matching = required.filter(({ root }) => root === graph.nodes[name]?.data.root);
                const stated = matching.find(({ current }) => current !== undefined);
                return Option.as(Array.head(matching), { currentVersion: stated?.current ?? null, dependencyCollection: stated?.at.join('.') ?? null });
            },
        ),
    updateVersion: (release, value) => Effect.map(readCrate(release), ({ edit, version }) => edit([{ ...version, value }])),
    updateDependencies: Effect.fnUntraced(function* (release, { graph, versions }) {
        const { edit, required } = yield* readCrate(release);
        const updates = required.flatMap((row) => Option.toArray(Option.all({ current: Option.fromUndefinedOr(row.current), value: Record.findFirst(graph.nodes, ({ data }) => data.root === row.root).pipe(Option.flatMap(([name]) => Record.get(versions, name))) })).map((stated) => ({ ...row, ...stated })));
        return edit(
            yield* Effect.filter(updates, ({ current, value, kind, key, file }) => {
                const requirement = current
                    .split(',')
                    .map((clause) => clause.replaceAll(/\s/gv, '').replace(/^(?=\d[^*x]*$)/iv, '^'))
                    .join(' ');
                const parsed = Result.getSuccess(Result.all([SemVerRange.parse(requirement), SemVer.parse(value.replace(/^[<=>^~]+\s*/v, ''))]));
                return parsed.pipe(
                    Option.filter(([range]) => release.preserved.has(kind) && range.pipe(SemVerRange.format, SemVer.parse, Result.isFailure)),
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

const afterAllProjectsVersioned = updateLocks('Cargo.lock', ['cargo', 'update', '--workspace']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default RustVersionActions;
