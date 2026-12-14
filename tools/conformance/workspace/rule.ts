import { posix } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { joinPathFragments, type NxJsonConfiguration, parseJson, readNxJson } from '@nx/devkit';
import { readNxMigrateConfig } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Ajv } from 'ajv';
import { Array, Effect, Formatter, Match, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import nxManifest from 'nx/package.json' with { type: 'json' };
import nxSchema from 'nx/schemas/nx-schema.json' with { type: 'json' };
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_ALLOWED_TAGS = ['release', 'docker', 'npm:public', 'npm:private', 'bench:headless', 'bench:host'] as const;
const COLLECTION_FIELDS = ['executors', 'generators'] as const;
const MACHINE_RUNTIME = /\bsw_vers\b|\/nix\/store\//u;

// --- [MODELS] --------------------------------------------------------------------------

const PackageManifest = Schema.Struct({
    ...Struct.Record(COLLECTION_FIELDS, Schema.optionalKey(Schema.String)),
    keywords: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    nx: Schema.optionalKey(Schema.Struct({ tags: Schema.String.pipe(Schema.Array, Schema.optionalKey) })),
});

const CollectionManifest = Schema.Struct(Struct.Record(COLLECTION_FIELDS, Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown))));

const CollectionEntry = Schema.Struct({ schema: Schema.NonEmptyString });

const Metadata = Schema.Struct({
    platforms: Schema.NonEmptyArray(NxWorkspace.Platform).check(Schema.isUnique()).pipe(Schema.optionalKey),
    technologies: Schema.NonEmptyArray(Schema.NonEmptyString).check(Schema.isUnique()).pipe(Schema.optionalKey),
    host: Schema.optionalKey(Schema.NonEmptyString),
});

const decodeMetadata = Schema.decodeUnknownResult(Metadata, { errors: 'all' });
const decodeCollectionEntry = Schema.decodeUnknownResult(CollectionEntry);
const decodeRuntimeInput = Schema.decodeUnknownOption(Schema.Struct({ runtime: Schema.String }));

// --- [SERVICES] ------------------------------------------------------------------------

const NX_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_NX = NX_VALIDATOR.compile(nxSchema);
const ALIGNED_PACKAGES = new Set([nxManifest.name, ...(readNxMigrateConfig(Struct.pick(nxManifest, ['name', 'version', 'nx-migrations'])).packageGroup ?? []).filter(({ version }) => version === '*').map(({ package: name }) => name)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeJson = <A>(text: string, schema: Schema.Decoder<A, never>): Result.Result<A, string> =>
    Result.try({ try: (): unknown => parseJson(text), catch: (cause) => (Error.isError(cause) ? cause.message : Formatter.format(cause)) }).pipe(Result.flatMap((parsed) => Schema.decodeUnknownResult(schema)(parsed).pipe(Result.mapError((cause) => cause.message))));

const collectRuntimes = (value: unknown, at: string): readonly (readonly [at: string, runtime: string])[] =>
    Match.value(value).pipe(
        Match.when(
            (held: unknown): held is readonly unknown[] => Array.isArray(held),
            (held) => held.flatMap((inner, index) => collectRuntimes(inner, `${at}.${index}`)),
        ),
        Match.when(Predicate.isReadonlyObject, (held) =>
            Option.match(decodeRuntimeInput(held), {
                onSome: ({ runtime }) => [[at, runtime] as const],
                onNone: () => Record.toEntries(held).flatMap(([key, inner]) => collectRuntimes(inner, `${at}.${key}`)),
            }),
        ),
        Match.orElse(Array.empty<readonly [at: string, runtime: string]>),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule<{ readonly allowedTags?: readonly string[] } | undefined>({
    name: 'workspace',
    category: 'reliability',
    description: 'Validates nx.json schema, portable runtime inputs, Nx package group version alignment, tag allowlist and metadata hygiene, Nx plugin collections, release project selection, and git-tracked ignored files.',
    implementation: ({ tree, projectGraph, fileMapCache, ruleOptions }) =>
        Effect.gen(function* () {
            const allowedTags = new Set(ruleOptions?.allowedTags ?? DEFAULT_ALLOWED_TAGS);
            const read = Result.try((): NxJsonConfiguration => readNxJson(tree) ?? {});
            const nxJson = Result.getOrElse(read, (): NxJsonConfiguration => ({}));
            const schemaViolations = Result.match(read, {
                onFailure: (cause) => [{ file: 'nx.json', message: `does not parse as Nx configuration, ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` }],
                onSuccess: (config) => (VALIDATE_NX(config) ? [] : [{ file: 'nx.json', message: NX_VALIDATOR.errorsText(VALIDATE_NX.errors, { dataVar: 'nx.json' }) }]),
            });
            const nodes = Record.values(projectGraph.nodes);
            const releaseProjects = nodes.filter(({ data: { release = {} } }) => Record.values<string, unknown>(release).some(Predicate.isNotUndefined));
            const [release, ignoredTracked] = yield* Effect.all(
                [
                    Result.isSuccess(read) && (nxJson.release !== undefined || releaseProjects.length > 0) && VALIDATE_NX({ release: nxJson.release })
                        ? Effect.tryPromise({
                              try: () => createNxReleaseConfig(projectGraph, fileMapCache.fileMap.projectFileMap, nxJson.release),
                              catch: (cause) => (Error.isError(cause) ? cause.message : Formatter.format(cause)),
                          }).pipe(Effect.result, Effect.asSome)
                        : Effect.succeedNone,
                    tree.exists('.git')
                        ? run(['git', 'ls-files', '-s', '-i', '--exclude-standard', '-c', '-z'], { cwd: tree.root }).pipe(
                              Effect.map(({ stdout }) =>
                                  Array.filterMap(stdout.split('\0'), (entry) => {
                                      const tab = entry.indexOf('\t');
                                      return tab > 0 && !entry.startsWith('160000 ') ? Result.succeed(entry.slice(tab + 1)) : Result.failVoid;
                                  }),
                              ),
                          )
                        : Effect.sync(Array.empty<string>),
                ],
                { concurrency: 'unbounded' },
            );
            const installed = pipe(
                Record.values(projectGraph.externalNodes ?? {}),
                Array.filter(({ type, data }) => type === 'npm' && ALIGNED_PACKAGES.has(data.packageName)),
                Array.groupBy(({ data }) => data.version),
                Record.collect((version, held) => `${version} (${Array.dedupe(held.map(({ data }) => data.packageName)).join(', ')})`),
            );
            const manifests = Record.fromEntries(
                nodes.flatMap(({ name, data: { root } }) => {
                    const file = joinPathFragments(root, 'package.json');
                    return Option.fromNullishOr(tree.isFile(file) ? tree.read(file, 'utf-8') : null).pipe(
                        Option.flatMap((text) => Result.getSuccess(decodeJson(text, PackageManifest))),
                        Option.map((manifest) => [name, manifest] as const),
                        Option.toArray,
                    );
                }),
            );
            const collections = nodes.flatMap(({ name, data: { root } }) => COLLECTION_FIELDS.flatMap((field) => Array.fromNullishOr(manifests[name]?.[field]).map((entry) => ({ name, field, file: joinPathFragments(root, entry) }))));
            const runtimeViolations = [...collectRuntimes(nxJson.namedInputs, 'namedInputs'), ...collectRuntimes(nxJson.targetDefaults, 'targetDefaults')].flatMap(([at, runtime]) =>
                MACHINE_RUNTIME.test(runtime) ? [{ file: 'nx.json', message: `${at} uses machine-specific runtime input ${Formatter.formatJson(runtime)}, drop sw_vers or /nix/store/ references` }] : [],
            );
            const violations: ConformanceViolation[] = [
                ...schemaViolations,
                ...runtimeViolations,
                ...(installed.length > 1 ? [{ workspaceViolation: true, message: `Installs nx and its migration group at ${installed.join('; ')}, move each to one version` }] : []),
                ...nodes.flatMap(({ name, data: { tags = [] } }) => {
                    const manifest = manifests[name];
                    const declared = new Set(manifest?.nx?.tags);
                    const inferred = new Set(manifest?.keywords?.map((keyword) => `npm:${keyword}`));
                    return tags.filter((tag) => !allowedTags.has(tag) && (declared.has(tag) || !inferred.has(tag))).map((tag) => ({ sourceProject: name, message: `carries unapproved tag ${tag}, use an allowed tag or project metadata instead` }));
                }),
                ...Array.filterMap(nodes, ({ name, data: { metadata = {} } }) => Result.flip(decodeMetadata(metadata)).pipe(Result.map(({ message }) => ({ sourceProject: name, message: `states invalid metadata, ${message}` })))),
                ...collections.flatMap(({ name, field, file }) =>
                    Option.fromNullishOr(tree.isFile(file) ? tree.read(file, 'utf-8') : null).pipe(
                        Result.fromOption(() => `${field} names a missing collection`),
                        Result.flatMap((text) => decodeJson(text, CollectionManifest).pipe(Result.mapError((reason) => `${field} collection does not parse, ${reason}`))),
                        Result.match({
                            onFailure: (message) => [{ sourceProject: name, file, message }],
                            onSuccess: (parsed) =>
                                Record.toEntries(parsed[field] ?? {}).flatMap(([entry, value]) =>
                                    Predicate.isString(value)
                                        ? []
                                        : Result.match(decodeCollectionEntry(value), {
                                              onFailure: ({ message }) => [{ sourceProject: name, file, message: `entry ${Formatter.formatJson(entry)} has invalid options schema, ${message}` }],
                                              onSuccess: ({ schema }) => {
                                                  const path = joinPathFragments(posix.dirname(file), schema);
                                                  return tree.isFile(path) ? [] : [{ sourceProject: name, file, message: `entry ${Formatter.formatJson(entry)} names missing schema ${path}` }];
                                              },
                                          }),
                                ),
                        }),
                    ),
                ),
                ...Option.toArray(release).flatMap(
                    Result.match({
                        onFailure: (reason): ConformanceViolation[] => [{ file: 'nx.json', message: `does not resolve release configuration, ${reason}` }],
                        onSuccess: ({ error, nxReleaseConfig }) => {
                            const selected = new Set(Record.values(nxReleaseConfig?.groups ?? {}).flatMap(({ projects }) => projects));
                            return error === null
                                ? releaseProjects.filter(({ name }) => !selected.has(name)).map(({ name }) => ({ sourceProject: name, message: 'holds release configuration outside nx.json release projects, select the project or drop it' }))
                                : [{ file: 'nx.json', message: `release ${error.code} ${Formatter.format(error.data)}` }];
                        },
                    }),
                ),
                ...ignoredTracked.map((file) => ({ file, message: 'is tracked by git while matched by .gitignore, untrack it or refine .gitignore so Nx hashes it consistently' })),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.provide(layer), Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
