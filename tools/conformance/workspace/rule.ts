import { join, posix, relative, resolve } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, joinPathFragments, normalizePath, parseJson, readNxJson, type Tree } from '@nx/devkit';
import { readNxMigrateConfig, readTsConfigWithoutFiles } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/paths';
import { Platform } from '@rasm/nx/platform';
import { Ajv } from 'ajv';
import { Array, Cause, Effect, Formatter, Match, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import nxManifest from 'nx/package.json' with { type: 'json' };
import nxSchema from 'nx/schemas/nx-schema.json' with { type: 'json' };
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FABRICATED_TAG = /^(?:technology|os|host):/iu;
const SUBPATH_FIELDS = ['exports', 'imports'] as const;
const COLLECTION_FIELDS = ['executors', 'generators'] as const;
const TSCONFIG_FILE = /^tsconfig(?:\..+)?\.json$/u;

// --- [MODELS] --------------------------------------------------------------------------

const Subpaths = Struct.Record(SUBPATH_FIELDS, Schema.optionalKey(Schema.Unknown));

const PackageManifest = Schema.Struct({ ...Subpaths, publishConfig: Schema.optionalKey(Schema.Struct(Subpaths)), ...Struct.Record(COLLECTION_FIELDS, Schema.optionalKey(Schema.String)) });

const CollectionManifest = Schema.Struct(Struct.Record(COLLECTION_FIELDS, Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown))));

const CollectionEntry = Schema.Struct({ schema: Schema.String });

const Metadata = Schema.Struct({
    platforms: Schema.optionalKey(Schema.NonEmptyArray(Platform).check(Schema.isUnique())),
    technologies: Schema.optionalKey(Schema.NonEmptyArray(Schema.NonEmptyString).check(Schema.isUnique())),
    host: Schema.optionalKey(Schema.NonEmptyString),
});

const TsConfig = Schema.Struct({ exclude: Schema.Array(Schema.String) });

// --- [SERVICES] ------------------------------------------------------------------------

const NX_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_NX = NX_VALIDATOR.compile(nxSchema);
const ALIGNED_PACKAGES = new Set([nxManifest.name, ...(readNxMigrateConfig(Struct.pick(nxManifest, ['name', 'version', 'nx-migrations'])).packageGroup ?? []).filter(({ version }) => version === '*').map(({ package: name }) => name)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readJson = <A>(tree: Tree, file: string, schema: Schema.Decoder<A, never>): Option.Option<A> => Option.fromNullishOr(tree.read(file, 'utf-8')).pipe(Option.flatMap(Option.liftThrowable((text: string): unknown => parseJson(text))), Option.flatMap(Schema.decodeUnknownOption(schema)));

const exportTargets = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (target) => [target]),
        Match.when(Predicate.isReadonlyObject, (record) => Record.values(record).flatMap(exportTargets)),
        Match.orElse(Array.empty<string>),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'workspace',
    category: 'reliability',
    description: 'Validates nx.json schema, Nx package group version alignment, tag and metadata hygiene, package entry points and collections, tsconfig outDir and exclude, and release project selection.',
    implementation: ({ tree, projectGraph, fileMapCache }) =>
        Effect.gen(function* () {
            const nxJson = readNxJson(tree) ?? {};
            const { error, nxReleaseConfig } = yield* Effect.tryPromise({
                try: () => createNxReleaseConfig(projectGraph, fileMapCache.fileMap.projectFileMap, nxJson.release),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to resolve nx.json release configuration'),
            });
            const nodes = Record.values(projectGraph.nodes);
            const selected = new Set(Record.values(nxReleaseConfig?.groups ?? {}).flatMap(({ projects }) => projects));
            const installed = pipe(
                Record.values(projectGraph.externalNodes ?? {}),
                Array.filter(({ type, data }) => type === 'npm' && ALIGNED_PACKAGES.has(data.packageName)),
                Array.groupBy(({ data }) => data.version),
                Record.collect((version, held) => `${version} (${Array.dedupe(held.map(({ data }) => data.packageName)).join(', ')})`),
            );
            const configs = nodes.flatMap(({ name, data: { root } }) =>
                tree
                    .children(root)
                    .filter((entry) => TSCONFIG_FILE.test(entry))
                    .flatMap((entry) => Option.toArray(Option.liftThrowable(readTsConfigWithoutFiles)(join(tree.root, root, entry))).map(({ options, raw }) => ({ name, root, file: joinPathFragments(root, entry), options, exclude: Schema.decodeUnknownOption(TsConfig)(raw).pipe(Option.map(Struct.get('exclude'))) }))),
            );
            const produced = [
                ...configs.flatMap(({ options: { outDir } }) => Array.fromNullishOr(outDir).map((folder) => normalizePath(relative(tree.root, folder)))),
                ...nodes.flatMap((node) => Record.keys(node.data.targets ?? {}).flatMap((target) => getOutputsForTargetAndConfiguration({ project: node.name, target }, {}, node))),
            ];
            const manifests = nodes.map(({ name, data: { root } }) => ({ name, root, file: joinPathFragments(root, 'package.json') })).flatMap((node) => Option.toArray(readJson(tree, node.file, PackageManifest)).map((manifest) => ({ ...node, manifest })));
            const subpaths = manifests.flatMap(({ name, file, manifest }) =>
                SUBPATH_FIELDS.flatMap((field) =>
                    Option.toArray(Option.all({ stated: Option.liftPredicate(manifest[field], Predicate.isReadonlyObject), published: Option.liftPredicate(manifest.publishConfig?.[field], Predicate.isReadonlyObject) })).map(({ stated, published }) => ({
                        name,
                        file,
                        field,
                        disagreeing: new Set(Record.keys(stated)).symmetricDifference(new Set(Record.keys(published))),
                    })),
                ),
            );
            const collections = manifests.flatMap(({ name, root, manifest }) => COLLECTION_FIELDS.flatMap((field) => Array.fromNullishOr(manifest[field]).map((entry) => ({ name, field, file: joinPathFragments(root, entry) }))));
            const violations = [
                ...(VALIDATE_NX(nxJson) ? [] : [{ file: 'nx.json', message: NX_VALIDATOR.errorsText(VALIDATE_NX.errors, { dataVar: 'nx.json' }) }]),
                ...(installed.length > 1 ? [{ workspaceViolation: true, message: `Installs nx and its migration group at ${installed.join('; ')}, move each to one version` }] : []),
                ...nodes.flatMap(({ name, data: { tags = [] } }) => tags.filter((tag) => FABRICATED_TAG.test(tag)).map((tag) => ({ sourceProject: name, message: `carries fabricated tag ${tag}, move it to project metadata instead` }))),
                ...Array.filterMap(nodes, ({ name, data: { metadata = {} } }) => Result.flip(Schema.decodeUnknownResult(Metadata, { errors: 'all' })(metadata)).pipe(Result.map(({ message }) => ({ sourceProject: name, message: `states invalid metadata, ${message}` })))),
                ...configs
                    .filter(({ root, options: { outDir, declarationDir }, exclude }) =>
                        Option.exists(exclude, (patterns) => new Set(patterns.map((pattern) => normalizePath(resolve(tree.root, root, pattern.replace(/\/\*\*$/u, ''))))).symmetricDifference(new Set(Array.filter([outDir, declarationDir], Predicate.isNotUndefined))).size === 0),
                    )
                    .map(({ name, file }) => ({ sourceProject: name, file, message: 'exclude restates the outDir and declarationDir TypeScript excludes by default, drop it' })),
                ...Array.dedupe(configs.flatMap(({ name, options: { outDir } }) => Array.fromNullishOr(outDir).map((folder) => ({ sourceProject: name, file: normalizePath(relative(tree.root, join(folder, 'package.json'))) }))))
                    .filter(({ file }) => tree.exists(file))
                    .map((found) => ({ ...found, message: 'sits in an outDir, where it breaks Node ESM package resolution' })),
                ...subpaths.flatMap(({ name, file, field, disagreeing }) =>
                    disagreeing
                        .values()
                        .map((subpath) => ({ sourceProject: name, file, message: `${field} and publishConfig.${field} disagree on subpath ${Formatter.formatJson(subpath)}` }))
                        .toArray(),
                ),
                ...manifests.flatMap(({ name, root, file, manifest }) =>
                    exportTargets(manifest.exports)
                        .filter((target) => !target.includes('*'))
                        .map((target) => joinPathFragments(root, target))
                        .filter((target) => !tree.exists(target) && !produced.some((output) => paths.isContained(posix.relative(output, target))))
                        .map((target) => ({ sourceProject: name, file, message: `exports names missing file ${target}` })),
                ),
                ...collections.filter(({ file }) => !tree.exists(file)).map(({ name, field, file }) => ({ sourceProject: name, file, message: `${field} names a missing collection` })),
                ...collections
                    .flatMap(({ name, field, file }) =>
                        Option.toArray(readJson(tree, file, CollectionManifest)).flatMap((parsed) =>
                            Record.collect(
                                Record.filterMap(parsed[field] ?? {}, (entry) => Schema.decodeUnknownResult(CollectionEntry)(entry)),
                                (entry, { schema }) => ({ sourceProject: name, file, entry, schema: joinPathFragments(posix.dirname(file), schema) }),
                            ),
                        ),
                    )
                    .filter(({ schema }) => !tree.exists(schema))
                    .map(({ sourceProject, file, entry, schema }) => ({ sourceProject, file, message: `entry ${Formatter.formatJson(entry)} names missing schema ${schema}` })),
                ...(error === null
                    ? nodes.filter(({ name, data: { release = {} } }) => !selected.has(name) && Record.values<string, unknown>(release).some(Predicate.isNotUndefined)).map(({ name }) => ({ sourceProject: name, message: 'holds release configuration outside nx.json release projects, select the project or drop it' }))
                    : [{ file: 'nx.json', message: `release ${error.code} ${Formatter.format(error.data)}` }]),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
