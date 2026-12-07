import { createRequire } from 'node:module';
import { posix } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import { joinPathFragments, normalizePath, parseJson, type ProjectGraphProjectNode, readNxJson, type Tree } from '@nx/devkit';
import { readModulePackageJson, readNxMigrateConfig } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/paths';
import { Ajv } from 'ajv';
import { Array, Cause, Effect, Formatter, Match, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FABRICATED_TAG = /^(?:technology|os|host):/iu;
const DEPENDENCY_FIELDS = ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] as const;
const COLLECTION_FIELDS = ['executors', 'generators'] as const;
const PRIVATE_PUBLISH_FIELDS = ['publishConfig', 'license', 'repository'] as const;
const REMOVED_TS_OPTIONS = ['baseUrl', 'out', 'outFile', 'charset', 'downlevelIteration', 'importsNotUsedAsValues', 'keyofStringsOnly', 'noImplicitUseStrict', 'noStrictGenericChecks', 'preserveValueImports', 'suppressExcessPropertyErrors', 'suppressImplicitAnyIndexErrors'] as const;
const TSCONFIG_FILE = /^tsconfig(?:\..+)?\.json$/u;
const SOURCE_TS_EXPORT = /(?<!\.d)\.[cm]?tsx?$/u;

// --- [MODELS] --------------------------------------------------------------------------

const DependencyMap = Schema.optionalKey(Schema.Record(Schema.String, Schema.String));
const UnknownMap = Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown));
const CollectionEntries = Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ schema: Schema.optionalKey(Schema.String) })])));

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        name: Schema.optionalKey(Schema.NonEmptyString),
        version: Schema.optionalKey(Schema.NonEmptyString),
        private: Schema.optionalKey(Schema.Boolean),
        license: Schema.optionalKey(Schema.NonEmptyString),
        repository: Schema.optionalKey(Schema.Unknown),
        files: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        imports: UnknownMap,
        exports: Schema.optionalKey(Schema.Unknown),
        publishConfig: Schema.optionalKey(Schema.Struct({ access: Schema.optionalKey(Schema.NonEmptyString), exports: Schema.optionalKey(Schema.Unknown), imports: UnknownMap })),
        dependencies: DependencyMap,
        devDependencies: DependencyMap,
        peerDependencies: DependencyMap,
        optionalDependencies: DependencyMap,
        executors: Schema.optionalKey(Schema.String),
        generators: Schema.optionalKey(Schema.String),
    }),
) {}

const RemovedTsOptions = Schema.Struct(Struct.Record(REMOVED_TS_OPTIONS, Schema.optionalKey(Schema.Unknown)));

const TsConfig = Schema.Struct({
    exclude: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    compilerOptions: Schema.optionalKey(
        Schema.Struct({
            resolveJsonModule: Schema.optionalKey(Schema.Boolean),
            noEmit: Schema.optionalKey(Schema.Boolean),
            emitDeclarationOnly: Schema.optionalKey(Schema.Boolean),
            ...RemovedTsOptions.fields,
        }),
    ),
});

const CollectionManifest = Schema.Struct({ executors: CollectionEntries, generators: CollectionEntries });

// --- [SERVICES] ------------------------------------------------------------------------

const require = createRequire(import.meta.url);
const NX_MANIFEST = readModulePackageJson('nx', [import.meta.dirname]).packageJson;
const NX_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_NX = NX_VALIDATOR.compile(Result.getOrThrow(Schema.decodeUnknownResult(Schema.Record(Schema.String, Schema.Unknown))(require('nx/schemas/nx-schema.json'))));
const ALIGNED_PACKAGES = new Set([NX_MANIFEST.name, ...(readNxMigrateConfig(NX_MANIFEST).packageGroup ?? []).filter(({ version }) => version === '*').map(({ package: name }) => name)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const METADATA_CHECKS = [
    { field: 'platforms', valid: Schema.is(Schema.NonEmptyArray(Schema.Literals(['darwin', 'linux', 'win32'])).check(Schema.isUnique())), hint: 'use non-empty subset of darwin, linux, win32' },
    { field: 'technologies', valid: Schema.is(Schema.NonEmptyArray(Schema.NonEmptyString).check(Schema.isUnique())), hint: 'use non-empty unique strings' },
    { field: 'host', valid: Schema.is(Schema.NonEmptyString), hint: 'use a non-empty string' },
] as const;

const readJson = <A>(tree: Tree, file: string, schema: Schema.Decoder<A, never>): Option.Option<A> => Option.fromNullishOr(tree.read(file, 'utf-8')).pipe(Option.flatMap(Option.liftThrowable((text: string): unknown => parseJson(text))), Option.flatMap(Schema.decodeUnknownOption(schema)));

const exportTargetStrings = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (entry) => [entry]),
        Match.when(Predicate.isReadonlyObject, (record) => Record.values(record).flatMap(exportTargetStrings)),
        Match.orElse(Array.empty<string>),
    );

const concreteExportTargets = (value: unknown): readonly string[] =>
    exportTargetStrings(value).filter((entry) => {
        const normalized = posix.normalize(normalizePath(entry));
        return !normalized.includes('*') && normalized !== 'dist' && !normalized.startsWith('dist/');
    });

const subpathSymmetryViolations = (name: string, field: 'exports' | 'imports', source: Record.ReadonlyRecord<string, unknown>, published: Record.ReadonlyRecord<string, unknown>) => [
    ...Array.difference(Record.keys(source), Record.keys(published)).map((key) => ({ sourceProject: name, message: `${name} publishConfig.${field} is missing subpath ${Formatter.formatJson(key)} declared in ${field}` })),
    ...Array.difference(Record.keys(published), Record.keys(source)).map((key) => ({ sourceProject: name, message: `${name} publishConfig.${field} declares extra subpath ${Formatter.formatJson(key)} absent from ${field}` })),
];

const collectionViolations = (tree: Tree, name: string, root: string, manifest: PackageManifest) =>
    COLLECTION_FIELDS.flatMap((field) =>
        Option.match(Option.fromUndefinedOr(manifest[field]), {
            onNone: Array.empty<{ readonly sourceProject: string; readonly message: string }>,
            onSome: (relative) => {
                const collectionPath = joinPathFragments(root, relative);
                const collectionDirectory = posix.dirname(collectionPath);
                return tree.exists(collectionPath)
                    ? Option.match(readJson(tree, collectionPath, CollectionManifest), {
                          onNone: Array.empty<{ readonly sourceProject: string; readonly message: string }>,
                          onSome: (parsed) =>
                              Record.toEntries(parsed[field] ?? {}).flatMap(([entryName, entry]) => {
                                  const schemaPath = Predicate.isString(entry) || entry.schema === undefined ? undefined : joinPathFragments(collectionDirectory, entry.schema);
                                  return schemaPath === undefined || tree.exists(schemaPath) ? [] : [{ sourceProject: name, message: `${name} ${field} entry ${Formatter.formatJson(entryName)} schema points to missing file ${schemaPath}` }];
                              }),
                      })
                    : [{ sourceProject: name, message: `${name} ${field} points to missing file ${collectionPath}` }];
            },
        }),
    );

const exportAndImportViolations = (tree: Tree, name: string, root: string, { exports: rawExports, imports: rawImports, publishConfig }: PackageManifest) => [
    ...(Predicate.isReadonlyObject(rawExports) && Predicate.isReadonlyObject(publishConfig?.exports) ? subpathSymmetryViolations(name, 'exports', rawExports, publishConfig.exports) : []),
    ...(Predicate.isReadonlyObject(rawExports)
        ? Record.toEntries(rawExports).flatMap(([subpath, target]) =>
              concreteExportTargets(target)
                  .map((entry) => joinPathFragments(root, entry))
                  .filter((resolved) => !tree.exists(resolved))
                  .map((resolved) => ({ sourceProject: name, message: `${name} exports[${Formatter.formatJson(subpath)}] points to missing file ${resolved}` })),
          )
        : []),
    ...(rawImports !== undefined && publishConfig?.exports !== undefined && publishConfig.imports === undefined ? [{ sourceProject: name, message: `${name} declares imports without publishConfig.imports on a package with publishConfig.exports` }] : []),
    ...(rawImports !== undefined && publishConfig?.imports !== undefined ? subpathSymmetryViolations(name, 'imports', rawImports, publishConfig.imports) : []),
];

const publishDisciplineViolations = (tree: Tree, name: string, root: string, manifest: PackageManifest) => {
    const normalizedRoot = paths.normalizeRoot(root);
    const isPluginPackage = tree.exists(joinPathFragments(root, '.claude-plugin/plugin.json'));
    return Match.value({ isWorkspaceRoot: normalizedRoot === '.', isPrivate: manifest.private === true, isPublishable: manifest.private !== true && manifest.version !== undefined }).pipe(
        Match.when({ isWorkspaceRoot: true }, Array.empty<{ readonly sourceProject: string; readonly message: string }>),
        Match.when({ isPrivate: true }, () => [
            ...PRIVATE_PUBLISH_FIELDS.filter((field) => manifest[field] !== undefined).map((field) => ({ sourceProject: name, message: `${name} is private and declares dead ${field}, drop it or publish the package` })),
            ...(!isPluginPackage && manifest.files !== undefined ? [{ sourceProject: name, message: `${name} is private and declares dead files, drop it or publish the package` }] : []),
        ]),
        Match.when({ isPublishable: true }, () => [
            ...(manifest.license === undefined ? [{ sourceProject: name, message: `${name} is publishable and omits license` }] : []),
            ...(manifest.repository === undefined ? [{ sourceProject: name, message: `${name} is publishable and omits repository` }] : []),
            ...(manifest.files === undefined || manifest.files.length === 0 ? [{ sourceProject: name, message: `${name} is publishable and omits files` }] : []),
            ...(manifest.publishConfig === undefined ? [{ sourceProject: name, message: `${name} is publishable and omits publishConfig` }] : []),
            ...(manifest.name?.startsWith('@') === true && manifest.publishConfig !== undefined && manifest.publishConfig.access === undefined ? [{ sourceProject: name, message: `${name} is a scoped publishable package and omits publishConfig.access` }] : []),
            ...(exportTargetStrings(manifest.exports).some((entry) => SOURCE_TS_EXPORT.test(entry)) && manifest.publishConfig?.exports === undefined ? [{ sourceProject: name, message: `${name} is publishable and exports TypeScript source files without publishConfig.exports` }] : []),
        ]),
        Match.orElse(Array.empty<{ readonly sourceProject: string; readonly message: string }>),
    );
};

const isDistPattern = (entry: string): boolean => {
    const normalized = posix.normalize(normalizePath(entry)).replace(/\/+$/u, '');
    return normalized === 'dist' || normalized === 'dist/**';
};

const isRedundantDistExclude = (exclude: readonly string[] | undefined): boolean => exclude?.length === 1 && exclude.some(isDistPattern);

const tsconfigViolations = (tree: Tree, name: string, root: string) =>
    tree
        .children(root)
        .filter((entry) => TSCONFIG_FILE.test(entry))
        .flatMap((entry) => {
            const tsconfigPath = joinPathFragments(root, entry);
            return Option.match(readJson(tree, tsconfigPath, TsConfig), {
                onNone: Array.empty<{ readonly sourceProject: string; readonly message: string }>,
                onSome: ({ exclude, compilerOptions }) => [
                    ...(compilerOptions?.resolveJsonModule === true && compilerOptions.noEmit !== true && compilerOptions.emitDeclarationOnly !== true ? [{ sourceProject: name, message: `${name} sets compilerOptions.resolveJsonModule in ${tsconfigPath} while emitting JavaScript` }] : []),
                    ...(compilerOptions?.noEmit !== true && isRedundantDistExclude(exclude) ? [{ sourceProject: name, message: `${name} sets redundant single-element exclude ["dist"] in ${tsconfigPath}, TypeScript excludes outDir automatically` }] : []),
                    ...Struct.keys(RemovedTsOptions.fields)
                        .filter((option) => compilerOptions?.[option] !== undefined)
                        .map((option) => ({ sourceProject: name, message: `${name} sets removed TypeScript compilerOptions.${option} in ${tsconfigPath}` })),
                ],
            });
        });

const packageViolations = (tree: Tree, nodes: readonly ProjectGraphProjectNode[]) => {
    const decoded = nodes.map((node) => ({ node, manifest: readJson(tree, joinPathFragments(node.data.root, 'package.json'), PackageManifest) }));
    const workspacePackages = new Set(decoded.flatMap(({ node, manifest }) => [node.name, ...Array.fromNullishOr(node.data.metadata?.js?.packageName), ...Array.fromNullishOr(Option.getOrUndefined(manifest)?.name)]));
    return decoded.flatMap(
        ({
            node: {
                name,
                data: { root },
            },
            manifest: maybeManifest,
        }) => {
            const distManifest = joinPathFragments(root, 'dist/package.json');
            return [
                ...tsconfigViolations(tree, name, root),
                ...Option.match(maybeManifest, {
                    onNone: Array.empty<{ readonly sourceProject: string; readonly message: string }>,
                    onSome: (manifest) => [
                        ...(tree.exists(distManifest) ? [{ sourceProject: name, message: `${name} emits ${distManifest}, which breaks Node ESM package resolution inside dist` }] : []),
                        ...((manifest.files ?? []).some((entry) => posix.normalize(normalizePath(entry)) === 'dist/package.json') ? [{ sourceProject: name, message: `${name} lists dist/package.json in package.json files` }] : []),
                        ...DEPENDENCY_FIELDS.flatMap((field) =>
                            Record.toEntries(manifest[field] ?? {})
                                .filter(([dependency, version]) => version.startsWith('workspace:') && !workspacePackages.has(dependency))
                                .map(([dependency]) => ({ sourceProject: name, message: `${name} depends on workspace package ${dependency}, which no workspace project provides` })),
                        ),
                        ...publishDisciplineViolations(tree, name, root, manifest),
                        ...exportAndImportViolations(tree, name, root, manifest),
                        ...collectionViolations(tree, name, root, manifest),
                    ],
                }),
            ];
        },
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'workspace',
    category: 'reliability',
    description: 'Validates nx.json schema, Nx package group version alignment, tag/platform/technology/host metadata hygiene, package/tsconfig integrity, and release project selection.',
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
            const violations = [
                ...(VALIDATE_NX(nxJson) ? [] : [{ file: 'nx.json', message: `nx.json ${NX_VALIDATOR.errorsText(VALIDATE_NX.errors)}` }]),
                ...(installed.length > 1 ? [{ workspaceViolation: true, message: `Installs nx and its migration group at ${installed.join('; ')}, move each to one version` }] : []),
                ...nodes.flatMap(({ name, data: { tags = [] } }) => tags.filter((tag) => FABRICATED_TAG.test(tag)).map((tag) => ({ sourceProject: name, message: `${name} carries fabricated tag ${tag}, move it to project metadata instead` }))),
                ...nodes.flatMap(({ name, data: { metadata } }) =>
                    METADATA_CHECKS.flatMap(({ field, valid, hint }) => {
                        const value: unknown = metadata?.[field];
                        return value === undefined || valid(value) ? [] : [{ sourceProject: name, message: `${name} states invalid metadata.${field} ${Formatter.formatJson(value)}, ${hint}` }];
                    }),
                ),
                ...packageViolations(tree, nodes),
                ...(error === null
                    ? nodes
                          .filter(({ name, data: { release = {} } }) => !selected.has(name) && Record.values<string, unknown>(release).some(Predicate.isNotUndefined))
                          .map(({ name }) => ({ sourceProject: name, message: `${name} holds release configuration outside nx.json release projects, select the project or drop it` }))
                    : [{ file: 'nx.json', message: `nx.json release ${error.code} ${Formatter.format(error.data)}` }]),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
