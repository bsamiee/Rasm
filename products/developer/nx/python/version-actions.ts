import { dirname, join } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/child/run';
import { clean, eq, explain, RANGE_PATTERN, satisfies } from '@renovatebot/pep440';
import { Array, Effect, Equal, Function, Option, Predicate, Record, Result, Schema, SemVer, Stream, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const SEPARATORS = /[\-._]+/gv;
const REQUIREMENT = /^\s*(?<name>[0-9a-z]+(?:[\-._]+[0-9a-z]+)*)\s*(?:\[[^\]]*\])?/iv;
const CLAUSE = new RegExp(RANGE_PATTERN, 'iu');
const EXACT_OPERATORS = new Set(['==', '===']);
const LOWER_BOUNDS = EXACT_OPERATORS.union(new Set(['~=', '>=']));
const PRERELEASES: Record.ReadonlyRecord<string, string> = { a: 'alpha', b: 'beta', rc: 'rc' };

// --- [TYPES] ---------------------------------------------------------------------------

const Table = Schema.Record(Schema.String, Schema.Unknown);
const Strings = Schema.Array(Schema.String);
const decodePylock = Schema.decodeUnknownEffect(Schema.Struct({ packages: Schema.Tuple([Schema.Struct({ version: Schema.String })]) }));
const ProjectFields = Schema.Struct({ name: Schema.String, version: Schema.String, dependencies: Schema.optionalKey(Strings), 'optional-dependencies': Schema.optionalKey(Schema.Record(Schema.String, Strings)) });
const Manifest = Schema.StructWithRest(Schema.Struct({ project: Schema.StructWithRest(ProjectFields, [Table]), 'dependency-groups': Schema.optionalKey(Schema.Record(Schema.String, Schema.Array(Schema.Union([Schema.String, Table])))) }), [Table]);
const decodeManifest = Schema.decodeUnknownEffect(Manifest);

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalize = (name: string) => name.toLowerCase().replaceAll(SEPARATORS, '-');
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
    const separator = String.indexOf(row, ';', head.length);
    const specifier = head === '' ? '' : row.slice(head.length, Option.getOrUndefined(separator));
    const marker = head === '' ? '' : Option.match(separator, { onNone: () => '', onSome: (at) => row.slice(at) });
    const clauses = specifier.trim().startsWith('@') ? [] : specifier.split(',').map(String.trim).filter(String.isNonEmpty);
    const pinned = clauses.length === 1 && Option.exists(Option.fromNullishOr(CLAUSE.exec(clauses.join(''))?.groups), ({ operator = '', prefix, version = '' }) => EXACT_OPERATORS.has(operator) && prefix === undefined && !version.includes('*'));
    return { head, name: normalize(parsed?.groups?.['name'] ?? ''), specifier, marker, bounded: clauses.length > 0, pinned };
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const PythonVersionActions: versionActions['Class'] = versionActions({
    manifests: [MANIFEST],
    options: Schema.Struct({ lock: Schema.optionalKey(Schema.NonEmptyString) }),
    decode: ({ text }) =>
        Toml.parse(text).pipe(
            Effect.fromResult,
            Effect.flatMap(decodeManifest),
            Effect.map((document) => {
                const groups = { dependencies: document.project.dependencies ?? [], ...Record.mapKeys(document.project['optional-dependencies'] ?? {}, (e) => `optional-dependencies.${e}`), ...Record.mapKeys(document['dependency-groups'] ?? {}, (g) => `dependency-groups.${g}`) };
                const requirements = Record.toEntries<string, readonly unknown[]>(groups).flatMap(([collection, rows]) => rows.filter(Predicate.isString).map((row) => ({ collection, ...parseRequirement(row) })));
                return { document, name: normalize(document.project.name), version: document.project.version, requirements };
            }),
        ),
})({
    readVersion: ({ manifest }) => toSemver(manifest.version),
    readRegistry: Effect.fnUntraced(function* ({ tree, options, root, read }) {
        const { name } = (yield* read()).manifest;
        const compile = ['uv', '--color', 'never', 'pip', 'compile', '--project', '.', '-', '--no-deps', '--quiet', '--format', 'pylock.toml'] as const;
        const currentVersion = yield* run(compile, { cwd: join(tree.root, UndefinedOr.map(options.lock, dirname) ?? root), stdin: Stream.encodeText(Stream.make(name)) }).pipe(
            Effect.flatMap(({ stdout }) => Effect.fromResult(Toml.parse(stdout))),
            Effect.flatMap(decodePylock),
            Effect.flatMap(({ packages }) => toSemver(packages[0].version)),
            Effect.catchIf((error) => Predicate.isTagged(error, 'ExitError') && Equal.equals(error.reason, { _tag: 'Exited', code: 1 }), Function.constant(Effect.succeed(null))),
        );
        return { currentVersion, logText: compile.join(' ') };
    }),
    readDependencies: Effect.fnUntraced(function* ({ actions, read }, projectGraph) {
        const names = new Set((yield* read()).manifest.requirements.map(Struct.get('name')));
        return yield* Effect.filter(
            projectGraph.dependencies[actions.projectGraphNode.name] ?? [],
            ({ target }) =>
                Effect.fromNullishOr(projectGraph.nodes[target]).pipe(
                    Effect.flatMap(({ data }) => read(joinPathFragments(data.root, MANIFEST))),
                    Effect.map(({ manifest }) => names.has(manifest.name)),
                    Effect.orElseSucceed(Function.constFalse),
                ),
            { concurrency: 'unbounded' },
        );
    }),
    readDependency: Effect.fnUntraced(
        function* ({ read }, projectGraph, dependencyProjectName) {
            const { data } = yield* Effect.fromNullishOr(projectGraph.nodes[dependencyProjectName]);
            const [own, dependency] = yield* Effect.all([read(), read(joinPathFragments(data.root, MANIFEST))], { concurrency: 'unbounded' });
            const bounded = yield* Effect.fromOption(Array.findFirst(own.manifest.requirements, (entry) => entry.name === dependency.manifest.name && entry.bounded));
            return { currentVersion: yield* toSemver(dependency.manifest.version), dependencyCollection: bounded.collection };
        },
        Effect.catchTag(['NoSuchElementError', 'SchemaError'], () => Effect.succeed({ currentVersion: null, dependencyCollection: null })),
    ),
    writeVersion: ({ text, manifest: { document } }, newVersion) => Effect.map(toPep440(newVersion), (version) => patch(text, { ...document, project: { ...document.project, version } })),
    updateDependencies: ({ actions, manifestsToUpdate, read }, { projectGraph, dependenciesToUpdate }) =>
        Record.isEmptyReadonlyRecord(dependenciesToUpdate)
            ? Effect.succeed([])
            : Effect.gen(function* () {
                  const updates = yield* Effect.forEach(Record.toEntries(dependenciesToUpdate), ([dep, next]) => Effect.all([Effect.fromNullishOr(projectGraph.nodes[dep]).pipe(Effect.flatMap(({ data }) => read(joinPathFragments(data.root, MANIFEST)))), toPep440(next)], { concurrency: 'unbounded' }), {
                      concurrency: 'unbounded',
                  });
                  const floors = new Map(updates.map(([{ manifest }, version]) => [manifest.name, version]));
                  const preserved = versionActions.preservedDependencyCollections(actions.finalConfigForProject.preserveMatchingDependencyRanges);
                  return yield* Effect.forEach(manifestsToUpdate, (file) =>
                      read(file).pipe(
                          Effect.flatMap(({ text, manifest: { document } }) => {
                              const rw = (row: string, collection: versionActions['DependencyCollection']): Result.Result<string, NxError> => {
                                  const { head, name, specifier, marker, bounded, pinned } = parseRequirement(row);
                                  return Option.match(bounded ? Option.fromUndefinedOr(floors.get(name)) : Option.none(), {
                                      onNone: () => Result.succeed(row),
                                      onSome: (version) => {
                                          const parsed = explain(version);
                                          const release = parsed?.release ?? [];
                                          const moved = specifier
                                              .split(',')
                                              .map((clause) => {
                                                  const groups = CLAUSE.exec(clause)?.groups ?? {};
                                                  const bound = groups['version'] ?? version;
                                                  const { length } = explain(bound)?.release ?? release;
                                                  const truncated = groups['prefix'] !== undefined || (!EXACT_OPERATORS.has(groups['operator'] ?? '') && parsed?.is_prerelease !== true && length < release.length);
                                                  return LOWER_BOUNDS.has(groups['operator'] ?? '') ? clause.replace(bound, truncated ? release.slice(0, length).join('.') : version) : clause;
                                              })
                                              .join(',');
                                          const [next, kept, refusal] =
                                              !pinned && preserved.has(collection)
                                                  ? [row, specifier, `"preserveMatchingDependencyRanges" is enabled for "${collection}" and the new version "${version}" is outside the current range "${row}" in manifest "${file}". Update the range before releasing.`]
                                                  : [`${head}${moved}${marker}`, moved, `${row}: excludes the released ${version} once each lower bound moves to it`];
                                          return satisfies(version, kept) ? Result.succeed(next) : Result.fail(NxError.of({ _tag: 'Refused', detail: refusal }, file));
                                      },
                                  });
                              };
                              return Result.gen(function* () {
                                  const dependencies = document.project.dependencies === undefined ? undefined : yield* Result.all(document.project.dependencies.map((r) => rw(r, 'dependencies')));
                                  const optional = document.project['optional-dependencies'] === undefined ? undefined : yield* Result.all(Record.map(document.project['optional-dependencies'], (rows) => Result.all(rows.map((r) => rw(r, 'optionalDependencies')))));
                                  const groups = document['dependency-groups'] === undefined ? undefined : yield* Result.all(Record.map(document['dependency-groups'], (rows) => Result.all(rows.map((e) => (Predicate.isString(e) ? rw(e, 'devDependencies') : Result.succeed(e))))));
                                  return { ...document, project: { ...document.project, ...(dependencies !== undefined && { dependencies }), ...(optional !== undefined && { 'optional-dependencies': optional }) }, ...(groups !== undefined && { 'dependency-groups': groups }) };
                              }).pipe(
                                  Effect.fromResult,
                                  Effect.map((updated) => ({ file, text: patch(text, updated) })),
                              );
                          }),
                      ),
                  );
              }),
});

const afterAllProjectsVersioned: ReturnType<typeof versionActions.updateLocks> = versionActions.updateLocks('uv.lock', ['uv', 'lock', '--no-locked', '--project', '.']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default PythonVersionActions;
