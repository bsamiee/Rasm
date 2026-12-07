import { posix } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import { joinPathFragments, normalizePath, parseJson, type ProjectGraphProjectNode, readNxJson, type Tree } from '@nx/devkit';
import { readNxMigrateConfig } from '@nx/devkit/internal';
import { Ajv } from 'ajv';
import { Array, Cause, Effect, Formatter, Match, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import nxManifest from 'nx/package.json' with { type: 'json' };
import nxSchema from 'nx/schemas/nx-schema.json' with { type: 'json' };
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FABRICATED_TAG = /^(?:technology|os|host):/iu;
const COLLECTION_FIELDS = ['executors', 'generators'] as const;
const TSCONFIG_FILE = /^tsconfig(?:\..+)?\.json$/u;

// --- [MODELS] --------------------------------------------------------------------------

const UnknownMap = Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown));

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        imports: UnknownMap,
        exports: Schema.optionalKey(Schema.Unknown),
        publishConfig: Schema.optionalKey(Schema.Struct({ exports: Schema.optionalKey(Schema.Unknown), imports: UnknownMap })),
        ...Struct.Record(COLLECTION_FIELDS, Schema.optionalKey(Schema.String)),
    }),
) {}

const Metadata = Schema.Struct({
    platforms: Schema.optionalKey(Schema.NonEmptyArray(Schema.Literals(['darwin', 'linux', 'win32'])).check(Schema.isUnique())),
    technologies: Schema.optionalKey(Schema.NonEmptyArray(Schema.NonEmptyString).check(Schema.isUnique())),
    host: Schema.optionalKey(Schema.NonEmptyString),
});

const TsConfig = Schema.Struct({
    exclude: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    compilerOptions: Schema.optionalKey(Schema.Struct({ noEmit: Schema.optionalKey(Schema.Boolean) })),
});

const CollectionManifest = Schema.Struct(Struct.Record(COLLECTION_FIELDS, Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ schema: Schema.optionalKey(Schema.String) })])))));

// --- [SERVICES] ------------------------------------------------------------------------

const NX_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_NX = NX_VALIDATOR.compile(nxSchema);
const ALIGNED_PACKAGES = new Set([nxManifest.name, ...(readNxMigrateConfig(Struct.pick(nxManifest, ['name', 'version', 'nx-migrations'])).packageGroup ?? []).filter(({ version }) => version === '*').map(({ package: name }) => name)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    ...(rawImports !== undefined && publishConfig?.imports !== undefined ? subpathSymmetryViolations(name, 'imports', rawImports, publishConfig.imports) : []),
];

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
                onSome: ({ exclude, compilerOptions }) => [...(compilerOptions?.noEmit !== true && isRedundantDistExclude(exclude) ? [{ sourceProject: name, message: `${name} sets redundant single-element exclude ["dist"] in ${tsconfigPath}, TypeScript excludes outDir automatically` }] : [])],
            });
        });

const packageViolations = (tree: Tree, nodes: readonly ProjectGraphProjectNode[]) => {
    const decoded = nodes.map((node) => ({ node, manifest: readJson(tree, joinPathFragments(node.data.root, 'package.json'), PackageManifest) }));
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
                    onSome: (manifest) => [...(tree.exists(distManifest) ? [{ sourceProject: name, message: `${name} emits ${distManifest}, which breaks Node ESM package resolution inside dist` }] : []), ...exportAndImportViolations(tree, name, root, manifest), ...collectionViolations(tree, name, root, manifest)],
                }),
            ];
        },
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'workspace',
    category: 'reliability',
    description: 'Validates nx.json schema, Nx package group version alignment, tag and metadata hygiene, package entry points and collections, tsconfig excludes, and release project selection.',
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
                ...Array.filterMap(nodes, ({ name, data: { metadata = {} } }) => Result.flip(Schema.decodeUnknownResult(Metadata, { errors: 'all' })(metadata)).pipe(Result.map(({ message }) => ({ sourceProject: name, message: `${name} states invalid metadata, ${message}` })))),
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
