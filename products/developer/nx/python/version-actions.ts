import { basename, dirname, join, posix } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments } from '@nx/devkit';
import type { PackageJsonDependencySection } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { updateLocks } from '@rasm/nx/release/update-locks';
import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { clean, eq, explain, satisfies } from '@renovatebot/pep440';
import { Array, Effect, Equal, Function, Option, Predicate, Record, Result, Schema, SemVer, Stream, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import { UvWorkspace } from '#/uv-workspace';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const REQUIREMENT = /^\s*(?<name>[0-9a-z]+(?:[\-._]+[0-9a-z]+)*)\s*(?:\[[^\]]*\])?/iv;
const EXACT_OPERATORS = new Set(['==', '===']);
const LOWER_BOUNDS = EXACT_OPERATORS.union(new Set(['~=', '>=']));
const PRERELEASES: Record.ReadonlyRecord<string, string> = { a: 'alpha', b: 'beta', rc: 'rc' };

// --- [TYPES] ---------------------------------------------------------------------------

const Table = Schema.Record(Schema.String, Schema.Unknown);
const Strings = Schema.Array(Schema.String);
const Distribution = Schema.Struct({ name: Schema.optionalKey(Schema.String), url: Schema.URLFromString });
const decodePylock = Schema.decodeUnknownEffect(Schema.Struct({ packages: Schema.Tuple([Schema.Struct({ version: Schema.String, sdist: Schema.optionalKey(Distribution), wheels: NxWorkspace.listOf(Distribution) })]) }));
const ProjectFields = Schema.Struct({ name: Schema.String, version: Schema.String, dependencies: Schema.optionalKey(Strings), 'optional-dependencies': Schema.optionalKey(Schema.Record(Schema.String, Strings)) });
const Manifest = Schema.StructWithRest(Schema.Struct({ project: Schema.StructWithRest(ProjectFields, [Table]), 'dependency-groups': Schema.optionalKey(Schema.Record(Schema.String, Schema.Array(Schema.Union([Schema.String, Table])))) }), [Table]);
const decodeManifest = Schema.decodeUnknownEffect(Manifest);

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSemver = (version: string) =>
    Option.fromNullishOr(explain(version)).pipe(
        Option.flatMap(({ release: [major = 0, minor = 0, micro = 0], pre }) => Option.getSuccess(SemVer.fromInput({ major, minor, patch: micro, prerelease: Array.fromNullishOr(pre).flatMap(([id = '', number = 0]) => [PRERELEASES[id] ?? id, number]) }))),
        Option.map(SemVer.format),
        Option.filter((form) => eq(form, version)),
        Effect.fromOption(() => NxError.of({ _tag: 'Unsupported', expected: 'SemVer', actual: version }, version)),
    );
const toPep440 = (version: string) =>
    Effect.fromOption(
        Option.filter(Option.fromNullishOr(clean(version)), (form) => explain(form)?.is_postrelease === false),
        () => NxError.of({ _tag: 'Unsupported', expected: 'PEP 440', actual: version }, version),
    );
const parseRequirement = (row: string) => {
    const parsed = REQUIREMENT.exec(row);
    const head = parsed?.[0] ?? '';
    const rest = row.slice(head.length);
    const [specifier = ''] = rest.split(';', 1);
    return { head, name: UvWorkspace.normalize(parsed?.groups?.['name'] ?? ''), specifier, marker: rest.slice(specifier.length), bounded: /^\s*[^\s@]/v.test(specifier), pinned: UvWorkspace.isExactPin(specifier) };
};
const raiseLowerBounds = (specifier: string, version: string) => {
    const { release, is_prerelease: prerelease } = explain(version) ?? { release: [], is_prerelease: false };
    return specifier
        .split(',')
        .map((clause) => {
            const { operator = '', prefix, version: bound = version } = UvWorkspace.clauses(clause)[0] ?? {};
            const { length } = explain(bound)?.release ?? release;
            const truncated = prefix !== undefined || (!EXACT_OPERATORS.has(operator) && !prerelease && length < release.length);
            return LOWER_BOUNDS.has(operator) ? clause.replace(bound, truncated ? release.slice(0, length).join('.') : version) : clause;
        })
        .join(',');
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const PythonVersionActions = versionActions({
    manifests: [MANIFEST],
    options: Schema.Struct({ lock: Schema.optionalKey(Schema.NonEmptyString) }),
    manifest: ({ text }) =>
        Toml.parse(text).pipe(
            Effect.fromResult,
            Effect.flatMap(decodeManifest),
            Effect.map((document) => {
                const groups = { dependencies: document.project.dependencies ?? [], ...Record.mapKeys(document.project['optional-dependencies'] ?? {}, (e) => `optional-dependencies.${e}`), ...Record.mapKeys(document['dependency-groups'] ?? {}, (g) => `dependency-groups.${g}`) };
                const requirements = Record.toEntries<string, readonly unknown[]>(groups).flatMap(([collection, rows]) => rows.filter(Predicate.isString).map((row) => ({ collection, ...parseRequirement(row) })));
                return { document, name: UvWorkspace.normalize(document.project.name), version: document.project.version, requirements };
            }),
        ),
})({
    readVersion: ({ manifest }) => toSemver(manifest.version),
    readRegistry: Effect.fnUntraced(function* ({ tree, options, root, read }, { file }) {
        const { manifest } = yield* read();
        const { filename, requirement, flags } = Predicate.isString(file) ? { filename: basename(file), requirement: `${manifest.name}==${manifest.version}`, flags: ['--universal', '--refresh'] } : { filename: undefined, requirement: manifest.name, flags: [] };
        const compile = ['uv', '--color', 'never', 'pip', 'compile', '--project', '.', '-', '--no-deps', ...flags, '--quiet', '--format', 'pylock.toml'] as const;
        const currentVersion = yield* runProcess(compile, { cwd: join(tree.root, UndefinedOr.map(options.lock, dirname) ?? root), stdin: Stream.encodeText(Stream.make(requirement)) }).pipe(
            Effect.flatMap(({ stdout }) => Effect.fromResult(Toml.parse(stdout))),
            Effect.flatMap(decodePylock),
            Effect.flatMap(({ packages: [{ version, sdist, wheels }] }) => (filename === undefined || [...wheels, ...Array.fromNullishOr(sdist)].some(({ name, url }) => (name ?? decodeURIComponent(posix.basename(url.pathname))) === filename) ? toSemver(version) : Effect.succeed(null))),
            Effect.catchIf((error) => Predicate.isTagged(error, 'ProcessError') && Equal.equals(error.reason, { _tag: 'Exited', code: 1 }), Function.constant(Effect.succeed(null))),
        );
        return { currentVersion, logText: compile.join(' ') };
    }),
    readDependency: Effect.fnUntraced(function* ({ read }, graph, name) {
        const { requirements } = (yield* read()).manifest;
        const dependency = yield* Effect.fromNullishOr(graph.nodes[name]).pipe(
            Effect.flatMap(({ data }) => read(joinPathFragments(data.root, MANIFEST))),
            Effect.option,
        );
        const rows = requirements.filter((row) => Option.exists(dependency, ({ manifest }) => manifest.name === row.name));
        const boundedRow = rows.find(Struct.get('bounded'));
        const currentVersion = yield* boundedRow === undefined ? Effect.succeed(null) : Effect.flatMap(Effect.fromOption(dependency), ({ manifest }) => toSemver(manifest.version));
        return Option.as(Array.head(rows), { currentVersion, dependencyCollection: boundedRow?.collection ?? null });
    }),
    writeVersion: ({ text, manifest: { document } }, newVersion) => Effect.map(toPep440(newVersion), (version) => patch(text, { ...document, project: { ...document.project, version } })),
    updateDependencies: Effect.fnUntraced(function* ({ file, text, manifest: { document }, preserved, read, outsideRange }, { graph, versions }) {
        const released = new Map(
            yield* Effect.forEach(
                Record.toEntries(versions),
                Effect.fnUntraced(function* ([name, next]) {
                    const { data } = yield* Effect.fromNullishOr(graph.nodes[name]);
                    const { manifest } = yield* read(joinPathFragments(data.root, MANIFEST));
                    return [manifest.name, yield* toPep440(next)] as const;
                }),
                { concurrency: 'unbounded' },
            ),
        );
        const raiseBounds = <A>(rows: readonly (A | string)[], collection: PackageJsonDependencySection) =>
            Result.all(
                rows.map((row): Result.Result<A | string, NxError> => {
                    const requirement = Predicate.isString(row) ? row : '';
                    const { head, name, specifier, marker, bounded, pinned } = parseRequirement(requirement);
                    return Option.match(bounded ? Option.fromUndefinedOr(released.get(name)) : Option.none(), {
                        onNone: () => Result.succeed(row),
                        onSome: (version) => {
                            const raisedSpecifier = raiseLowerBounds(specifier, version);
                            const [next, range, refusal] =
                                !pinned && preserved.has(collection)
                                    ? [row, specifier, outsideRange({ collection, current: requirement, version }, file)]
                                    : [`${head}${raisedSpecifier}${marker}`, raisedSpecifier, NxError.of({ _tag: 'Refused', detail: `${requirement}: excludes the released ${version} once each lower bound moves to it` }, file)];
                            return satisfies(version, range) ? Result.succeed(next) : Result.fail(refusal);
                        },
                    });
                }),
            );
        const { dependencies, 'optional-dependencies': optional } = document.project;
        const { 'dependency-groups': groups } = document;
        const raisedTables = yield* Effect.fromResult(
            Result.all({ dependencies: raiseBounds(dependencies ?? [], 'dependencies'), optional: Result.all(Record.map(optional ?? {}, (rows) => raiseBounds(rows, 'optionalDependencies'))), groups: Result.all(Record.map(groups ?? {}, (rows) => raiseBounds(rows, 'devDependencies'))) }),
        );
        const project = { ...document.project, ...(dependencies !== undefined && { dependencies: raisedTables.dependencies }), ...(optional !== undefined && { 'optional-dependencies': raisedTables.optional }) };
        return [{ file, text: patch(text, { ...document, project, ...(groups !== undefined && { 'dependency-groups': raisedTables.groups }) }) }];
    }),
});

const afterAllProjectsVersioned = updateLocks('uv.lock', ['uv', 'lock', '--no-locked', '--no-frozen', '--project', '.']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default PythonVersionActions;
