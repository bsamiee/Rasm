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
const TSCONFIG_FILE = /^tsconfig(?:\..+)?\.json$/u;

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

const RemovedTsOptions = Schema.Struct({
    baseUrl: Schema.optionalKey(Schema.Unknown),
    out: Schema.optionalKey(Schema.Unknown),
    outFile: Schema.optionalKey(Schema.Unknown),
    charset: Schema.optionalKey(Schema.Unknown),
    downlevelIteration: Schema.optionalKey(Schema.Unknown),
    importsNotUsedAsValues: Schema.optionalKey(Schema.Unknown),
    keyofStringsOnly: Schema.optionalKey(Schema.Unknown),
    noImplicitUseStrict: Schema.optionalKey(Schema.Unknown),
    noStrictGenericChecks: Schema.optionalKey(Schema.Unknown),
    preserveValueImports: Schema.optionalKey(Schema.Unknown),
    suppressExcessPropertyErrors: Schema.optionalKey(Schema.Unknown),
    suppressImplicitAnyIndexErrors: Schema.optionalKey(Schema.Unknown),
});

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
const ENCODE_JSON = Schema.encodeUnknownResult(Schema.fromJsonString(Schema.Unknown));
const formatJson = (value: unknown): string => Result.getOrElse(ENCODE_JSON(value), () => Formatter.format(value));

// --- [OPERATIONS] ----------------------------------------------------------------------

const METADATA_CHECKS = [
    { field: 'platforms', valid: Schema.is(Schema.NonEmptyArray(Schema.Literals(['darwin', 'linux', 'win32'])).check(Schema.isUnique())), hint: 'use non-empty subset of darwin, linux, win32' },
    { field: 'technologies', valid: Schema.is(Schema.NonEmptyArray(Schema.NonEmptyString).check(Schema.isUnique())), hint: 'use non-empty unique strings' },
    { field: 'host', valid: Schema.is(Schema.NonEmptyString), hint: 'use a non-empty string' },
] as const;

const readJson = <A>(tree: Tree, file: string, schema: Schema.Decoder<A, never>): Option.Option<A> => Option.fromNullishOr(tree.read(file, 'utf-8')).pipe(Option.flatMap(Option.liftThrowable((text: string): unknown => parseJson(text))), Option.flatMap(Schema.decodeUnknownOption(schema)));

const concreteExportTargets = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (entry) => {
            const normalized = posix.normalize(normalizePath(entry));
            return !normalized.includes('*') && normalized !== 'dist' && !normalized.startsWith('dist/') ? [entry] : [];
        }),
        Match.when(Predicate.isReadonlyObject, (record) => Record.values(record).flatMap(concreteExportTargets)),
        Match.orElse(Array.empty<string>),
    );

const subpathSymmetryViolations = (name: string, field: 'exports' | 'imports', source: Record.ReadonlyRecord<string, unknown>, published: Record.ReadonlyRecord<string, unknown>) => [
    ...Array.difference(Record.keys(source), Record.keys(published)).map((key) => ({ sourceProject: name, message: `${name} publishConfig.${field} is missing subpath ${formatJson(key)} declared in ${field}` })),
    ...Array.difference(Record.keys(published), Record.keys(source)).map((key) => ({ sourceProject: name, message: `${name} publishConfig.${field} declares extra subpath ${formatJson(key)} absent from ${field}` })),
];

const collectionViolations = (tree: Tree, name: string, root: string, manifest: PackageManifest) =>
    COLLECTION_FIELDS.flatMap((field) =>
        Option.match(Option.fromUndefinedOr(manifest[field]), {
            onNone: Array.empty<{ readonly sourceProject: string; readonly message: string }>,
            onSome: (relative) => {
                const collectionPath = joinPathFragments(root, relative);
                const collectionDir = posix.dirname(collectionPath);
                return tree.exists(collectionPath)
                    ? Option.match(readJson(tree, collectionPath, CollectionManifest), {
                          onNone: Array.empty<{ readonly sourceProject: string; readonly message: string }>,
                          onSome: (parsed) =>
                              Record.toEntries(parsed[field] ?? {}).flatMap(([entryName, entry]) => {
                                  const schemaPath = Predicate.isString(entry) || entry.schema === undefined ? undefined : joinPathFragments(collectionDir, entry.schema);
                                  return schemaPath === undefined || tree.exists(schemaPath) ? [] : [{ sourceProject: name, message: `${name} ${field} entry ${formatJson(entryName)} schema points to missing file ${schemaPath}` }];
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
                  .map((resolved) => ({ sourceProject: name, message: `${name} exports[${formatJson(subpath)}] points to missing file ${resolved}` })),
          )
        : []),
    ...(rawImports !== undefined && publishConfig?.exports !== undefined && publishConfig.imports === undefined ? [{ sourceProject: name, message: `${name} declares imports without publishConfig.imports on a package with publishConfig.exports` }] : []),
    ...(rawImports !== undefined && publishConfig?.imports !== undefined ? subpathSymmetryViolations(name, 'imports', rawImports, publishConfig.imports) : []),
];

const publishDisciplineViolations = (tree: Tree, name: string, root: string, pkg: PackageManifest) => {
    const normalizedRoot = paths.normalizeRoot(root);
    const isPluginPackage = tree.exists(joinPathFragments(root, '.claude-plugin/plugin.json'));
    return Match.value({ isWorkspaceRoot: normalizedRoot === '.', isPrivate: pkg.private === true, isPublishable: pkg.private !== true && pkg.version !== undefined }).pipe(
        Match.when({ isWorkspaceRoot: true }, Array.empty<{ readonly sourceProject: string; readonly message: string }>),
        Match.when({ isPrivate: true }, () => [
            ...PRIVATE_PUBLISH_FIELDS.filter((field) => pkg[field] !== undefined).map((field) => ({ sourceProject: name, message: `${name} is private and declares dead ${field}, drop it or publish the package` })),
            ...(!isPluginPackage && pkg.files !== undefined ? [{ sourceProject: name, message: `${name} is private and declares dead files, drop it or publish the package` }] : []),
        ]),
        Match.when({ isPublishable: true }, () => [
            ...(pkg.license === undefined ? [{ sourceProject: name, message: `${name} is publishable and omits license` }] : []),
            ...(pkg.repository === undefined ? [{ sourceProject: name, message: `${name} is publishable and omits repository` }] : []),
            ...(pkg.files === undefined || pkg.files.length === 0 ? [{ sourceProject: name, message: `${name} is publishable and omits files` }] : []),
            ...(pkg.publishConfig === undefined ? [{ sourceProject: name, message: `${name} is publishable and omits publishConfig` }] : []),
            ...(pkg.name?.startsWith('@') === true && pkg.publishConfig !== undefined && pkg.publishConfig.access === undefined ? [{ sourceProject: name, message: `${name} is a scoped publishable package and omits publishConfig.access` }] : []),
        ]),
        Match.orElse(Array.empty<{ readonly sourceProject: string; readonly message: string }>),
    );
};

const isRedundantDistExclude = (exclude: readonly string[] | undefined): boolean =>
    exclude?.length === 1 &&
    (() => {
        const normalized = posix.normalize(normalizePath(exclude[0] ?? '')).replace(/\/+$/u, '');
        return normalized === 'dist' || normalized === 'dist/**';
    })();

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
                        .map((option) => ({ sourceProject: name, message: `${name} sets removed TypeScript 6 compilerOptions.${option} in ${tsconfigPath}` })),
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
            manifest,
        }) => {
            const distPkg = joinPathFragments(root, 'dist/package.json');
            return [
                ...tsconfigViolations(tree, name, root),
                ...Option.match(manifest, {
                    onNone: Array.empty<{ readonly sourceProject: string; readonly message: string }>,
                    onSome: (pkg) => [
                        ...(tree.exists(distPkg) ? [{ sourceProject: name, message: `${name} emits ${distPkg}, which breaks Node ESM package resolution inside dist` }] : []),
                        ...((pkg.files ?? []).some((entry) => posix.normalize(normalizePath(entry)) === 'dist/package.json') ? [{ sourceProject: name, message: `${name} lists dist/package.json in package.json files` }] : []),
                        ...DEPENDENCY_FIELDS.flatMap((field) =>
                            Record.toEntries(pkg[field] ?? {})
                                .filter(([dep, version]) => version.startsWith('workspace:') && !workspacePackages.has(dep))
                                .map(([dep]) => ({ sourceProject: name, message: `${name} depends on workspace package ${dep}, which no workspace project provides` })),
                        ),
                        ...publishDisciplineViolations(tree, name, root, pkg),
                        ...exportAndImportViolations(tree, name, root, pkg),
                        ...collectionViolations(tree, name, root, pkg),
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
                        return value === undefined || valid(value) ? [] : [{ sourceProject: name, message: `${name} states invalid metadata.${field} ${formatJson(value)}, ${hint}` }];
                    }),
                ),
                ...packageViolations(tree, nodes),
                ...(error === null
                    ? nodes.filter(({ name, data: { release = {} } }) => !selected.has(name) && Record.values(release).some(Predicate.isNotUndefined)).map(({ name }) => ({ sourceProject: name, message: `${name} holds release configuration outside nx.json release projects, select the project or drop it` }))
                    : [{ file: 'nx.json', message: `nx.json release ${error.code} ${Formatter.format(error.data)}` }]),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
