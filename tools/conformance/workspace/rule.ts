import { execFile } from 'node:child_process';
import { posix } from 'node:path';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { joinPathFragments, parseJson, readNxJson, type Tree } from '@nx/devkit';
import { readNxMigrateConfig } from '@nx/devkit/internal';
import { Platform } from '@rasm/nx/workspace/platform';
import { Ajv } from 'ajv';
import { Array, Cause, Effect, Formatter, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import nxManifest from 'nx/package.json' with { type: 'json' };
import nxSchema from 'nx/schemas/nx-schema.json' with { type: 'json' };
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_ALLOWED_TAGS = ['release', 'docker', 'npm:public', 'npm:private'] as const;
const COLLECTION_FIELDS = ['executors', 'generators'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const PackageCollections = Schema.Struct(Struct.Record(COLLECTION_FIELDS, Schema.optionalKey(Schema.String)));

const CollectionManifest = Schema.Struct(Struct.Record(COLLECTION_FIELDS, Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown))));

const CollectionEntry = Schema.Struct({ schema: Schema.String });

const Metadata = Schema.Struct({
    platforms: Schema.NonEmptyArray(Platform).check(Schema.isUnique()).pipe(Schema.optionalKey),
    technologies: Schema.NonEmptyArray(Schema.NonEmptyString).check(Schema.isUnique()).pipe(Schema.optionalKey),
    host: Schema.optionalKey(Schema.NonEmptyString),
});

// --- [SERVICES] ------------------------------------------------------------------------

const NX_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_NX = NX_VALIDATOR.compile(nxSchema);
const ALIGNED_PACKAGES = new Set([nxManifest.name, ...(readNxMigrateConfig(Struct.pick(nxManifest, ['name', 'version', 'nx-migrations'])).packageGroup ?? []).filter(({ version }) => version === '*').map(({ package: name }) => name)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readJson = <A>(tree: Tree, file: string, schema: Schema.Decoder<A, never>): Option.Option<A> =>
    Option.fromNullishOr(tree.read(file, 'utf-8')).pipe(
        Option.flatMap((text) => Result.getSuccess(Result.try((): unknown => parseJson(text)))),
        Option.flatMap((parsed) => Schema.decodeUnknownOption(schema)(parsed)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule<{ readonly allowedTags?: readonly string[] } | undefined>({
    name: 'workspace',
    category: 'reliability',
    description: 'Validates nx.json schema, Nx package group version alignment, tag allowlist and metadata hygiene, Nx plugin collections, release project selection, and git-tracked ignored files.',
    implementation: ({ tree, projectGraph, fileMapCache, ruleOptions }) =>
        Effect.gen(function* () {
            const allowedTags = new Set(ruleOptions?.allowedTags ?? DEFAULT_ALLOWED_TAGS);
            const nxJson = readNxJson(tree) ?? {};
            const { error, nxReleaseConfig } = yield* Effect.tryPromise({
                try: () => createNxReleaseConfig(projectGraph, fileMapCache.fileMap.projectFileMap, nxJson.release),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to resolve nx.json release configuration'),
            });
            const ignoredTracked = yield* Effect.when(
                Effect.callback<string, Cause.UnknownError>((resume) => {
                    const child = execFile('git', ['ls-files', '-s', '-i', '--exclude-standard', '-c', '-z'], { cwd: tree.root, maxBuffer: 16 * 1024 * 1024 }, (err, stdout) => {
                        resume(err === null ? Effect.succeed(stdout) : Effect.fail(new Cause.UnknownError(err, 'Failed to query git-tracked ignored files')));
                    });
                    return Effect.sync(() => {
                        child.kill();
                    });
                }).pipe(
                    Effect.map((stdout) =>
                        stdout
                            .split('\0')
                            .filter((entry) => entry.length > 0 && !entry.startsWith('160000 '))
                            .flatMap((entry) => Array.fromNullishOr(entry.split('\t')[1])),
                    ),
                ),
                Effect.succeed(tree.exists('.git')),
            ).pipe(Effect.map(Option.getOrElse(Array.empty<string>)));
            const nodes = Record.values(projectGraph.nodes);
            const selected = new Set(Record.values(nxReleaseConfig?.groups ?? {}).flatMap(({ projects }) => projects));
            const installed = pipe(
                Record.values(projectGraph.externalNodes ?? {}),
                Array.filter(({ type, data }) => type === 'npm' && ALIGNED_PACKAGES.has(data.packageName)),
                Array.groupBy(({ data }) => data.version),
                Record.collect((version, held) => `${version} (${Array.dedupe(held.map(({ data }) => data.packageName)).join(', ')})`),
            );
            const collections = nodes.flatMap(({ name, data: { root } }) =>
                Option.toArray(readJson(tree, joinPathFragments(root, 'package.json'), PackageCollections)).flatMap((manifest) =>
                    COLLECTION_FIELDS.flatMap((field) => Array.fromNullishOr(manifest[field]).map((entry) => ({ name, field, file: joinPathFragments(root, entry) }))),
                ),
            );
            const violations: ConformanceViolation[] = [
                ...(VALIDATE_NX(nxJson) ? [] : [{ file: 'nx.json', message: NX_VALIDATOR.errorsText(VALIDATE_NX.errors, { dataVar: 'nx.json' }) }]),
                ...(installed.length > 1 ? [{ workspaceViolation: true, message: `Installs nx and its migration group at ${installed.join('; ')}, move each to one version` }] : []),
                ...nodes.flatMap(({ name, data: { tags = [] } }) => tags.filter((tag) => !allowedTags.has(tag)).map((tag) => ({ sourceProject: name, message: `carries unapproved tag ${tag}, use an allowed tag or project metadata instead` }))),
                ...Array.filterMap(nodes, ({ name, data: { metadata = {} } }) => Result.flip(Schema.decodeUnknownResult(Metadata, { errors: 'all' })(metadata)).pipe(Result.map(({ message }) => ({ sourceProject: name, message: `states invalid metadata, ${message}` })))),
                ...collections.filter(({ file }) => !tree.exists(file)).map(({ name, field, file }) => ({ sourceProject: name, file, message: `${field} names a missing collection` })),
                ...collections
                    .flatMap(({ name, field, file }) =>
                        Option.match(readJson(tree, file, CollectionManifest), {
                            onNone: Array.empty,
                            onSome: (parsed) =>
                                Record.collect(
                                    Record.filterMap(parsed[field] ?? {}, (entry) => Schema.decodeUnknownResult(CollectionEntry)(entry)),
                                    (entry, { schema }) => ({ sourceProject: name, file, entry, schema: joinPathFragments(posix.dirname(file), schema) }),
                                ),
                        }),
                    )
                    .filter(({ schema }) => !tree.exists(schema))
                    .map(({ sourceProject, file, entry, schema }) => ({ sourceProject, file, message: `entry ${Formatter.formatJson(entry)} names missing schema ${schema}` })),
                ...(error === null
                    ? nodes.filter(({ name, data: { release = {} } }) => !selected.has(name) && Record.values<string, unknown>(release).some(Predicate.isNotUndefined)).map(({ name }) => ({ sourceProject: name, message: 'holds release configuration outside nx.json release projects, select the project or drop it' }))
                    : [{ file: 'nx.json', message: `release ${error.code} ${Formatter.format(error.data)}` }]),
                ...ignoredTracked.map((file) => ({ file, message: 'is tracked by git while matched by .gitignore, untrack it or refine .gitignore so Nx hashes it consistently' })),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
