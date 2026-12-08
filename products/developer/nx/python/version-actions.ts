import { dirname, join } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments, type ProjectGraphProjectNode, type Tree } from '@nx/devkit';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/run';
import { clean, eq, explain, RANGE_PATTERN, satisfies } from '@renovatebot/pep440';
import { Array, Cause, Effect, Equal, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue, SemVer, Stream, String, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const CLAUSE = new RegExp(RANGE_PATTERN, 'iu');
const EXACT_OPERATORS = new Set(['==', '===']);
const LOWER_BOUNDS = EXACT_OPERATORS.union(new Set(['~=', '>=']));
const PRERELEASES: Record.ReadonlyRecord<string, string> = { a: 'alpha', b: 'beta', rc: 'rc' };

// --- [MODELS] --------------------------------------------------------------------------

const Table = Schema.Record(Schema.String, Schema.Unknown);
const Pylock = Schema.Struct({ packages: Schema.Tuple([Schema.Struct({ version: Schema.String })]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalize = (name: string) => name.toLowerCase().replaceAll(/[-_.]+/gu, '-');

const toSemver = (version: string) =>
    Option.fromNullishOr(explain(version)).pipe(
        Option.flatMap(({ release: [major = 0, minor = 0, micro = 0], pre }) => Option.getSuccess(SemVer.fromInput({ major, minor, patch: micro, prerelease: Array.fromNullishOr(pre).flatMap(([id = '', number = 0]) => [PRERELEASES[id] ?? id, number]) }))),
        Option.map(SemVer.format),
        Option.filter((form) => eq(form, version)),
        Effect.fromOption(() => new Cause.UnknownError(version, `${version}: no SemVer form, use at most three release numbers and a prerelease`)),
    );

const toPep440 = (version: string) =>
    Effect.fromOption(
        Option.filter(Option.fromNullishOr(clean(version)), (form) => explain(form)?.is_postrelease === false),
        () => new Cause.UnknownError(version, `${version}: no PEP 440 form, use prerelease id alpha, beta, or rc`),
    );

const parseRequirement = (row: string) => {
    const { head = '', name = '', specifier = '', marker = '' } = /^(?<head>\s*(?<name>[a-z0-9](?:[a-z0-9._-]*[a-z0-9])?)\s*(?:\[[^\]]*\])?)(?<specifier>[^;]*)(?<marker>.*)$/isu.exec(row)?.groups ?? {};
    const clauses = specifier.trim().startsWith('@') ? [] : specifier.split(',').map(String.trim).filter(String.isNonEmpty);
    const pinned = clauses.length === 1 && Option.exists(Option.fromNullishOr(CLAUSE.exec(clauses.join(''))?.groups), ({ operator = '', prefix, version = '' }) => EXACT_OPERATORS.has(operator) && prefix === undefined && !version.includes('*'));
    return { head, name: normalize(name), specifier, marker, bounded: clauses.length > 0, pinned };
};

const decodeManifest = (text: string, { file = MANIFEST, preserved = new Set(), floors = new Map() }: { readonly file?: string; readonly preserved?: ReadonlySet<versionActions['DependencyCollection']>; readonly floors?: ReadonlyMap<string, string> } = {}) => {
    const requirement = (collection: versionActions['DependencyCollection']) =>
        Schema.String.pipe(
            Schema.decode({
                decode: SchemaGetter.transformEffect((row: string, options) => {
                    const { head, name, specifier, marker, bounded, pinned } = parseRequirement(row);
                    return Option.filter(Option.fromUndefinedOr(floors.get(name)), () => bounded).pipe(
                        Option.match({
                            onNone: () => Effect.succeed(row),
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
                                return Effect.filterOrFail(
                                    Effect.succeed(next),
                                    () => satisfies(version, kept),
                                    () => new SchemaIssue.InvalidValue({ message: refusal }, row, options),
                                );
                            },
                        }),
                    );
                }),
                encode: SchemaGetter.passthrough(),
            }),
        );
    return Toml.parse(text).pipe(
        Effect.fromResult,
        Effect.flatMap(
            Schema.decodeUnknownEffect(
                Schema.StructWithRest(
                    Schema.Struct({
                        project: Schema.StructWithRest(
                            Schema.Struct({
                                name: Schema.String,
                                version: Schema.String,
                                dependencies: Schema.Array(requirement('dependencies')).pipe(Schema.optionalKey),
                                'optional-dependencies': Schema.Record(Schema.String, Schema.Array(requirement('optionalDependencies'))).pipe(Schema.optionalKey),
                            }),
                            [Table],
                        ),
                        'dependency-groups': Schema.Record(Schema.String, Schema.Array(Schema.Union([requirement('devDependencies'), Table]))).pipe(Schema.optionalKey),
                    }),
                    [Table],
                ),
            ),
        ),
    );
};

const readManifest = (tree: Tree, { data }: ProjectGraphProjectNode) =>
    versionActions.readText(tree, joinPathFragments(data.root, MANIFEST)).pipe(
        Effect.flatMap((text) => decodeManifest(text)),
        Effect.map(({ project: { name, version, dependencies = [], 'optional-dependencies': extras = {} }, 'dependency-groups': groups = {} }) => ({
            name: normalize(name),
            version,
            requirements: Record.toEntries<string, readonly unknown[]>({ dependencies, ...Record.mapKeys(extras, (extra) => `optional-dependencies.${extra}`), ...Record.mapKeys(groups, (group) => `dependency-groups.${group}`) }).flatMap(([collection, rows]) =>
                rows.filter(Predicate.isString).map((row) => ({ collection, ...parseRequirement(row) })),
            ),
        })),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const PythonVersionActions: versionActions['Class'] = versionActions({
    manifests: [MANIFEST],
    options: Schema.Struct({ lock: Schema.optionalKey(Schema.NonEmptyString) }),
    readVersion: ({ text }) => decodeManifest(text).pipe(Effect.flatMap(({ project: { version } }) => toSemver(version))),
    readRegistry: Effect.fnUntraced(function* ({ actions, tree, options, root }) {
        const { name } = yield* readManifest(tree, actions.projectGraphNode);
        const compile = ['uv', '--color', 'never', 'pip', 'compile', '--project', '.', '-', '--no-deps', '--quiet', '--format', 'pylock.toml'] as const;
        const currentVersion = yield* run(compile, { cwd: join(tree.root, UndefinedOr.map(options.lock, dirname) ?? root), stdin: Stream.encodeText(Stream.make(name)) }).pipe(
            Effect.flatMap(({ stdout }) => Effect.fromResult(Toml.parse(stdout))),
            Effect.flatMap(Schema.decodeUnknownEffect(Pylock)),
            Effect.flatMap(({ packages }) => toSemver(packages[0].version)),
            Effect.catchIf(
                (error) => Predicate.isTagged(error, 'ExitError') && Equal.equals(error.reason, { _tag: 'Exited', code: 1 }),
                () => Effect.succeed(null),
            ),
        );
        return { currentVersion, logText: compile.join(' ') };
    }),
    readDependencies: Effect.fnUntraced(function* ({ actions, tree }, projectGraph) {
        const { requirements } = yield* readManifest(tree, actions.projectGraphNode);
        const names = new Set(requirements.map(({ name }) => name));
        return yield* Effect.filter(projectGraph.dependencies[actions.projectGraphNode.name] ?? [], ({ target }) =>
            Effect.fromNullishOr(projectGraph.nodes[target]).pipe(
                Effect.flatMap((node) => readManifest(tree, node)),
                Effect.map(({ name }) => names.has(name)),
                Effect.orElseSucceed(() => false),
            ),
        );
    }),
    readDependency: Effect.fnUntraced(
        function* ({ actions, tree }, projectGraph, dependencyProjectName) {
            const dependencyNode = yield* Effect.fromNullishOr(projectGraph.nodes[dependencyProjectName]);
            const [{ requirements }, dependency] = yield* Effect.all([readManifest(tree, actions.projectGraphNode), readManifest(tree, dependencyNode)], { concurrency: 'unbounded' });
            const bounded = yield* Effect.fromOption(Array.findFirst(requirements, (entry) => entry.name === dependency.name && entry.bounded));
            return { currentVersion: yield* toSemver(dependency.version), dependencyCollection: bounded.collection };
        },
        Effect.catchTag(['NoSuchElementError', 'SchemaError'], () => Effect.succeed({ currentVersion: null, dependencyCollection: null })),
    ),
    writeVersion: ({ text }, newVersion) => Effect.all([toPep440(newVersion), decodeManifest(text)]).pipe(Effect.map(([version, parsed]) => patch(text, { ...parsed, project: { ...parsed.project, version } }))),
    updateDependencies: ({ actions, tree, manifestsToUpdate }, { projectGraph, dependenciesToUpdate }) =>
        Effect.forEach(Record.toEntries(dependenciesToUpdate), ([dependencyName, nextVersion]) => Effect.all([Effect.flatMap(Effect.fromNullishOr(projectGraph.nodes[dependencyName]), (node) => readManifest(tree, node)), toPep440(nextVersion)], { concurrency: 'unbounded' }), { concurrency: 'unbounded' }).pipe(
            Effect.flatMap((updates) => {
                const floors = new Map(updates.map(([{ name }, version]) => [name, version]));
                const preserved = versionActions.preservedDependencyCollections(actions.finalConfigForProject.preserveMatchingDependencyRanges);
                return Effect.forEach(
                    manifestsToUpdate,
                    Effect.fnUntraced(function* (file) {
                        const text = yield* versionActions.readText(tree, file);
                        const patched = patch(text, yield* decodeManifest(text, { file, preserved, floors }));
                        return yield* Effect.sync(() => tree.write(file, patched)).pipe(Effect.as(`Updated ${floors.size} dependencies in ${file}`), Effect.when(Effect.succeed(patched !== text)), Effect.map(Option.getOrElse(() => `No dependency updates needed in ${file}`)));
                    }),
                );
            }),
            Effect.when(Effect.succeed(!Record.isEmptyReadonlyRecord(dependenciesToUpdate))),
            Effect.map(Option.getOrElse(Array.empty<string>)),
        ),
});

const afterAllProjectsVersioned = versionActions.updateLocks('uv.lock', ['uv', 'lock', '--no-locked', '--project', '.']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default PythonVersionActions;
