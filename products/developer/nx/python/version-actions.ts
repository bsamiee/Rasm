import { dirname, join } from 'node:path';
import { patch } from '@decimalturn/toml-patch';
import { joinPathFragments, type ProjectGraphProjectNode, type Tree } from '@nx/devkit';
import { updateLocks } from '@rasm/nx/update-locks';
import { versionActions } from '@rasm/nx/version-actions';
import { run } from '@rasm/process/run';
import { clean, eq, explain, RANGE_PATTERN, satisfies } from '@renovatebot/pep440';
import { Array, Cause, Effect, Option, Predicate, Result, Schema, SchemaGetter, SchemaIssue, SemVer, Stream, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

type DependencyCollection = ReturnType<typeof versionActions.preservedDependencyCollections> extends ReadonlySet<infer K> ? K : never;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const CLAUSE = new RegExp(RANGE_PATTERN, 'iu');
const LOWER_BOUNDS = new Set(['==', '===', '~=', '>=']);
const EXACT_OPERATORS = new Set(['==', '===']);
const PRERELEASES: Readonly<Record<string, string>> = { a: 'alpha', b: 'beta', rc: 'rc' };
const NOT_FOUND_IN_REGISTRY = /\bwas\s+not\s+found\s+in\s+the\b/u;
const NONE = { currentVersion: null, dependencyCollection: null } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Table = Schema.Record(Schema.String, Schema.Unknown);
const Options = Schema.Struct({ lock: Schema.optionalKey(Schema.NonEmptyString) });

const Manifest = (requirement: Schema.Codec<string>, optionalRequirement: Schema.Codec<string> = requirement, groupRequirement: Schema.Codec<string> = requirement) =>
    Schema.StructWithRest(
        Schema.Struct({
            project: Schema.StructWithRest(
                Schema.Struct({
                    name: Schema.String,
                    version: Schema.String,
                    dependencies: Schema.Array(requirement).pipe(Schema.optionalKey),
                    'optional-dependencies': Schema.Record(Schema.String, Schema.Array(optionalRequirement)).pipe(Schema.optionalKey),
                }),
                [Table],
            ),
            'dependency-groups': Schema.Record(Schema.String, Schema.Array(Schema.Union([groupRequirement, Table]))).pipe(Schema.optionalKey),
        }),
        [Table],
    );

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
    const trimmed = specifier.trim();
    const isDirectUrl = trimmed.startsWith('@');
    const clauses = isDirectUrl
        ? []
        : trimmed
              .split(',')
              .map((part) => part.trim())
              .filter(String.isNonEmpty);
    const single = clauses.length === 1 ? CLAUSE.exec(clauses[0] ?? '')?.groups : undefined;
    const isExactPin = single !== undefined && EXACT_OPERATORS.has(single['operator'] ?? '') && single['prefix'] === undefined && !(single['version'] ?? '').includes('*');
    return { head, name: normalize(name), specifier, marker, bounded: String.isNonEmpty(trimmed) && !isDirectUrl, isRange: clauses.length > 0 && !isExactPin };
};

const parseManifest = (text: string, requirement: Schema.Codec<string> = Schema.String, optionalRequirement: Schema.Codec<string> = requirement, groupRequirement: Schema.Codec<string> = requirement) =>
    Toml.parse(text).pipe(Effect.fromResult, Effect.flatMap(Schema.decodeUnknownEffect(Manifest(requirement, optionalRequirement, groupRequirement))));

const readManifest = (tree: Tree, { data }: ProjectGraphProjectNode) => {
    const manifestPath = joinPathFragments(data.root, MANIFEST);
    return versionActions.readText(tree, manifestPath).pipe(
        Effect.flatMap((text) => parseManifest(text)),
        Effect.map(({ project: { name, version, dependencies = [], 'optional-dependencies': extras = {} }, 'dependency-groups': groups = {} }) => ({
            manifestPath,
            name: normalize(name),
            version,
            requirements: [
                ...dependencies.map((row) => ({ collection: 'dependencies', ...parseRequirement(row) })),
                ...Object.entries(extras).flatMap(([extra, rows]) => rows.map((row) => ({ collection: `optional-dependencies.${extra}`, ...parseRequirement(row) }))),
                ...Object.entries(groups).flatMap(([group, rows]) => rows.filter(Predicate.isString).map((row) => ({ collection: `dependency-groups.${group}`, ...parseRequirement(row) }))),
            ],
        })),
    );
};

const rewriteRequirement = (collection: DependencyCollection, file: string, preserved: ReadonlySet<DependencyCollection>, floors: ReadonlyMap<string, string>) =>
    Schema.String.pipe(
        Schema.decode({
            decode: SchemaGetter.transformEffect((row: string, options) => {
                const { head, name, specifier, marker, bounded, isRange } = parseRequirement(row);
                const version = floors.get(name);
                if (version === undefined || !bounded) {
                    return Effect.succeed(row);
                }
                if (isRange && preserved.has(collection)) {
                    return satisfies(version, specifier)
                        ? Effect.succeed(row)
                        : Effect.fail(
                              new SchemaIssue.InvalidValue(
                                  {
                                      message: `"preserveMatchingDependencyRanges" is enabled for "${collection}" and the new version "${version}" is outside the current range "${row}" in manifest "${file}". Update the range before releasing.`,
                                  },
                                  row,
                                  options,
                              ),
                          );
                }
                const parsed = explain(version);
                const release = parsed?.release ?? [];
                const next = specifier
                    .split(',')
                    .map((clause) => {
                        const { operator = '', version: bound = version, prefix } = CLAUSE.exec(clause)?.groups ?? {};
                        if (!LOWER_BOUNDS.has(operator)) {
                            return clause;
                        }
                        const { length } = explain(bound)?.release ?? release;
                        const keepPrefix = prefix !== undefined || (!EXACT_OPERATORS.has(operator) && parsed?.is_prerelease !== true && length < release.length);
                        return clause.replace(bound, keepPrefix ? release.slice(0, length).join('.') : version);
                    })
                    .join(',');
                return satisfies(version, next) ? Effect.succeed(`${head}${next}${marker}`) : Effect.fail(new SchemaIssue.InvalidValue({ message: `${row}: excludes the released ${version} once each lower bound moves to it` }, row, options));
            }),
            encode: SchemaGetter.passthrough(),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const PythonVersionActions: ReturnType<typeof versionActions> = versionActions({
    manifests: [MANIFEST],
    options: Options,
    readVersion: (text) => parseManifest(text).pipe(Effect.flatMap(({ project: { version } }) => toSemver(version))),
    readRegistry: Effect.fnUntraced(function* ({ actions, tree, options, root }) {
        const { name } = yield* readManifest(tree, actions.projectGraphNode);
        const cwd = join(tree.root, options.lock === undefined ? root : dirname(options.lock));
        const compile = ['uv', '--color', 'never', 'pip', 'compile', '--project', '.', '-', '--no-deps', '--quiet', '--format', 'pylock.toml'] as const;
        const outcome = yield* Effect.result(run(compile, { cwd, stdin: Stream.encodeText(Stream.make(name)) }));
        if (Result.isFailure(outcome)) {
            const caught = outcome.failure;
            if (caught._tag === 'ExitError' && NOT_FOUND_IN_REGISTRY.test(caught.stderr)) {
                return { currentVersion: null, logText: compile.join(' ') };
            }
            return yield* caught;
        }
        const { packages } = yield* Toml.parse(outcome.success.stdout).pipe(Effect.fromResult, Effect.flatMap(Schema.decodeUnknownEffect(Pylock)));
        return { currentVersion: yield* toSemver(packages[0].version), logText: compile.join(' ') };
    }),
    readDependencies: Effect.fnUntraced(function* ({ actions, tree }, projectGraph) {
        const { requirements } = yield* readManifest(tree, actions.projectGraphNode);
        const names = new Set(requirements.map(Struct.get('name')));
        return yield* Effect.filter(projectGraph.dependencies[actions.projectGraphNode.name] ?? [], ({ target }) => {
            const node = projectGraph.nodes[target];
            return node === undefined
                ? Effect.succeed(false)
                : readManifest(tree, node).pipe(
                      Effect.map(({ name }) => names.has(name)),
                      Effect.orElseSucceed(() => false),
                  );
        });
    }),
    readDependency: Effect.fnUntraced(
        function* ({ actions, tree }, projectGraph, dependencyProjectName) {
            const dependencyNode = projectGraph.nodes[dependencyProjectName];
            if (dependencyNode === undefined) {
                return NONE;
            }
            const [{ requirements }, dependency] = yield* Effect.all([readManifest(tree, actions.projectGraphNode), readManifest(tree, dependencyNode)], { concurrency: 'unbounded' });
            const bounded = requirements.find((entry) => entry.name === dependency.name && entry.bounded);
            if (bounded === undefined) {
                return NONE;
            }
            return { currentVersion: yield* toSemver(dependency.version), dependencyCollection: bounded.collection };
        },
        Effect.catchTags({
            NoSuchElementError: () => Effect.succeed(NONE),
            SchemaError: () => Effect.succeed(NONE),
        }),
    ),
    writeVersion: (text, newVersion) => Effect.all([toPep440(newVersion), parseManifest(text)]).pipe(Effect.map(([version, parsed]) => patch(text, { ...parsed, project: { ...parsed.project, version } }))),
    updateDependencies: Effect.fnUntraced(function* ({ actions, tree, manifestsToUpdate }, projectGraph, dependenciesToUpdate) {
        const entries = Object.entries(dependenciesToUpdate);
        if (entries.length === 0) {
            return [];
        }
        const floors = new Map(
            yield* Effect.forEach(
                entries,
                Effect.fnUntraced(function* ([dependencyName, nextVersion]) {
                    const node = yield* Effect.fromNullishOr(projectGraph.nodes[dependencyName]);
                    const [{ name }, pep] = yield* Effect.all([readManifest(tree, node), toPep440(nextVersion)], { concurrency: 'unbounded' });
                    return [name, pep] as const;
                }),
                { concurrency: 'unbounded' },
            ),
        );
        const preserved = versionActions.preservedDependencyCollections(actions.finalConfigForProject.preserveMatchingDependencyRanges);
        return yield* Effect.forEach(
            manifestsToUpdate,
            Effect.fnUntraced(function* (file) {
                const text = yield* versionActions.readText(tree, file);
                const updated = yield* parseManifest(text, rewriteRequirement('dependencies', file, preserved, floors), rewriteRequirement('optionalDependencies', file, preserved, floors), rewriteRequirement('devDependencies', file, preserved, floors));
                const patched = patch(text, updated);
                if (patched === text) {
                    return `No dependency updates needed in ${file}`;
                }
                tree.write(file, patched);
                return `Updated ${floors.size} dependencies in ${file}`;
            }),
        );
    }),
});

const afterAllProjectsVersioned: ReturnType<typeof updateLocks> = updateLocks('uv.lock', ['uv', 'lock', '--no-locked', '--project', '.']);

// --- [EXPORTS] -------------------------------------------------------------------------

export { afterAllProjectsVersioned };
export default PythonVersionActions;
