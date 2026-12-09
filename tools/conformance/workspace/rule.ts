import { dirname, join, posix, relative, resolve } from 'node:path';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, joinPathFragments, normalizePath, parseJson, readNxJson, type Tree } from '@nx/devkit';
import { readNxMigrateConfig } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/workspace/paths';
import { Platform } from '@rasm/nx/workspace/platform';
import { API, type CompilerOptions, ModuleKind, type ParsedCommandLine } from '@typescript/native/sync';
import { Ajv } from 'ajv';
import { Array, Cause, Effect, Formatter, Function, Match, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import nxManifest from 'nx/package.json' with { type: 'json' };
import nxSchema from 'nx/schemas/nx-schema.json' with { type: 'json' };
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FABRICATED_TAG = /^(?:technology|os|host):/iu;
const COLLECTION_FIELDS = ['executors', 'generators'] as const;
const TSCONFIG_FILE = /^tsconfig(?:\..+)?\.json$/u;
const TS_DEFAULT_EXCLUDES = ['node_modules', 'bower_components', 'jspm_packages'] as const;
const PASSTHROUGH_EXPORTS = new Set(['./package.json', './tsconfig.base.json', './executors.json', './generators.json', './*.css', './**/*.css']);
const FORBIDDEN_PATH_REF = /(?:^|\/)src(?:\/|$)|(?:^|\/)index\.ts$/u;
const MULTI_COMMAND = /(?:\r?\n|&&|\|\||;)/u;
const ARTICLE_OPENER = /^(?:a|an|the)\s/iu;
const NODE_CODEGEN = /\b(?:node|tsdown)\b/u;
const WEB_CONCEPT_ROOT = /^libs\/typescript\/web\/(?<concept>[^/]+)$/u;

// --- [MODELS] --------------------------------------------------------------------------

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        description: Schema.optionalKey(Schema.String),
        main: Schema.optionalKey(Schema.String),
        module: Schema.optionalKey(Schema.String),
        types: Schema.optionalKey(Schema.String),
        typings: Schema.optionalKey(Schema.String),
        bin: Schema.optionalKey(Schema.Unknown),
        files: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        sideEffects: Schema.Union([Schema.Boolean, Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
        exports: Schema.optionalKey(Schema.Unknown),
        imports: Schema.optionalKey(Schema.Unknown),
        publishConfig: Schema.Struct({
            exports: Schema.optionalKey(Schema.Unknown),
            imports: Schema.optionalKey(Schema.Unknown),
        }).pipe(Schema.optionalKey),
        executors: Schema.optionalKey(Schema.String),
        generators: Schema.optionalKey(Schema.String),
        dependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        devDependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        nx: Schema.Struct({
            targets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
        }).pipe(Schema.optionalKey),
    }),
) {}

const CollectionManifest = Schema.Struct(Struct.Record(COLLECTION_FIELDS, Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown))));

const CollectionEntry = Schema.Struct({ schema: Schema.String });

const CompilerOptionsRecord = Schema.Record(Schema.String, Schema.Unknown);

const Metadata = Schema.Struct({
    platforms: Schema.NonEmptyArray(Platform).check(Schema.isUnique()).pipe(Schema.optionalKey),
    technologies: Schema.NonEmptyArray(Schema.NonEmptyString).check(Schema.isUnique()).pipe(Schema.optionalKey),
    host: Schema.optionalKey(Schema.NonEmptyString),
});

class TsConfigRaw extends Schema.Opaque<TsConfigRaw>()(
    Schema.Struct({
        extends: Schema.Union([Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
        files: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        exclude: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        compilerOptions: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
    }),
) {}

const TargetCommandShape = Schema.Struct({
    command: Schema.optionalKey(Schema.String),
    options: Schema.Struct({
        command: Schema.optionalKey(Schema.String),
        commands: Schema.Union([Schema.String, Schema.Struct({ command: Schema.optionalKey(Schema.String) })]).pipe(Schema.Array, Schema.optionalKey),
    }).pipe(Schema.optionalKey),
    configurations: Schema.Record(
        Schema.String,
        Schema.Struct({
            command: Schema.optionalKey(Schema.String),
            commands: Schema.Union([Schema.String, Schema.Struct({ command: Schema.optionalKey(Schema.String) })]).pipe(Schema.Array, Schema.optionalKey),
        }),
    ).pipe(Schema.optionalKey),
});

// --- [SERVICES] ------------------------------------------------------------------------

const NX_VALIDATOR = new Ajv({ strict: false, allErrors: true });
const VALIDATE_NX = NX_VALIDATOR.compile(nxSchema);
const ALIGNED_PACKAGES = new Set([nxManifest.name, ...(readNxMigrateConfig(Struct.pick(nxManifest, ['name', 'version', 'nx-migrations'])).packageGroup ?? []).filter(({ version }) => version === '*').map(({ package: name }) => name)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const TS_DEFAULT_OPTIONS: Record.ReadonlyRecord<string, (value: unknown, effective: CompilerOptions) => boolean> = {
    strict: (value) => value === true,
    esModuleInterop: (value) => value === true,
    allowSyntheticDefaultImports: (value) => value === true,
    isolatedModules: (value, effective) => value === true && effective.verbatimModuleSyntax === true,
    declaration: (value, effective) => value === true && effective.composite === true,
    incremental: (value, effective) => value === true && effective.composite === true,
    moduleResolution: (value, effective) => (value === 'nodenext' && effective.module === ModuleKind.NodeNext) || (value === 'bundler' && effective.module === ModuleKind.Preserve),
    moduleDetection: (value, effective) => value === 'auto' || (value === 'force' && (effective.module === ModuleKind.NodeNext || effective.module === ModuleKind.Preserve)),
    resolveJsonModule: (value, effective) => value === true && (effective.module === ModuleKind.NodeNext || effective.module === ModuleKind.Preserve),
    useDefineForClassFields: (value) => value === true,
    declarationMap: (value) => value === false,
    allowJs: (value) => value === false,
    checkJs: (value) => value === false,
};

const readJson = <A>(tree: Tree, file: string, schema: Schema.Decoder<A, never>): Result.Result<A, string> =>
    Option.fromNullishOr(tree.read(file, 'utf-8')).pipe(
        Result.fromOption(() => `cannot read ${file}`),
        Result.flatMap((text) => Result.try({ try: (): unknown => parseJson(text), catch: (cause) => (Error.isError(cause) ? cause.message : Formatter.format(cause)) })),
        Result.flatMap((parsed) => Schema.decodeUnknownResult(schema)(parsed).pipe(Result.mapError((cause) => cause.message))),
    );

const exportTargets = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (target) => [target]),
        Match.when(Predicate.isReadonlyObject, (record) => Record.values(record).flatMap(exportTargets)),
        Match.orElse(Array.empty<string>),
    );

const isUnknownArray = (value: unknown): value is readonly unknown[] => globalThis.Array.isArray(value);

const collectStrings = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (text) => [text]),
        Match.when(isUnknownArray, (items) => items.flatMap(collectStrings)),
        Match.when(Predicate.isReadonlyObject, (record) => Record.values(record).flatMap(collectStrings)),
        Match.orElse(Array.empty<string>),
    );

const isPlainRecord = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isReadonlyObject(value) && !globalThis.Array.isArray(value);

const sameJson = (left: unknown, right: unknown): boolean =>
    Object.is(left, right) ||
    (isUnknownArray(left) && isUnknownArray(right) && left.length === right.length && left.every((item, index) => sameJson(item, right[index]))) ||
    (isPlainRecord(left) && isPlainRecord(right) && Record.keys(left).length === Record.keys(right).length && Record.keys(left).every((key) => Record.has(right, key) && sameJson(left[key], right[key])));

const extractTargetCommands = (configuration: unknown): readonly string[] =>
    Schema.decodeUnknownOption(TargetCommandShape)(configuration).pipe(
        Option.map(({ command, options, configurations }) => [
            ...Array.fromNullishOr(command),
            ...Array.fromNullishOr(options?.command),
            ...(options?.commands ?? []).flatMap((item) => (Predicate.isString(item) ? [item] : Array.fromNullishOr(item.command))),
            ...Record.values(configurations ?? {}).flatMap((nested) => [...Array.fromNullishOr(nested.command), ...(nested.commands ?? []).flatMap((item) => (Predicate.isString(item) ? [item] : Array.fromNullishOr(item.command)))]),
        ]),
        Option.getOrElse(Array.empty<string>),
    );

const toDistJs = (sourcePath: string): string => `./dist/${sourcePath.slice(2, -3)}.js`;

const isPassthroughExport = (key: string): boolean => PASSTHROUGH_EXPORTS.has(key) || /^\.\/[^*]+\.css$/u.test(key);

const isConditionalSubpath = (subpath: string, target: unknown): target is Record.ReadonlyRecord<string, string> => {
    const prefix = `${subpath}/`;
    return isPlainRecord(target) && Record.keys(target).length > 0 && Record.values(target).every((entry) => Predicate.isString(entry) && entry.startsWith(prefix) && entry.endsWith('.ts') && !entry.slice(prefix.length, -3).includes('/'));
};

const parseOptionsRecord = (api: API, json: unknown, configDirectory: string): Result.Result<Record.ReadonlyRecord<string, unknown>, void> =>
    Result.try({ try: (): unknown => api.parseJsonConfigFileContent(json, { configDirectory }).options, catch: Function.constVoid }).pipe(Result.flatMap((value) => Schema.decodeUnknownResult(CompilerOptionsRecord)(value).pipe(Result.mapError(Function.constVoid))));

const check = {
    tsconfig: (options: { readonly treeRoot: string; readonly api: API; readonly name: string; readonly root: string; readonly entry: string }) => {
        const { treeRoot, api, name, root, entry } = options;
        const file = joinPathFragments(root, entry);
        const fullPath = join(treeRoot, file);
        return Result.try({
            try: () => {
                const read = api.readConfigFile(fullPath);
                const parsed = api.parseConfigFile(fullPath);
                const failure = read.error ?? parsed.errors.find((diag) => diag.code !== 18_003);
                const rawValue: unknown = parsed.raw ?? {};
                return failure === undefined
                    ? Schema.decodeUnknownResult(TsConfigRaw)(rawValue).pipe(
                          Result.mapError((cause) => ({ sourceProject: name, file, message: `does not parse as a tsconfig, ${cause.message}` })),
                          Result.map((raw) => ({ name, root, file, fullPath, parsed, raw, isSolution: raw.files?.length === 0, isConcrete: entry !== 'tsconfig.base.json' && raw.files?.length !== 0 })),
                      )
                    : Result.fail({ sourceProject: name, file, message: `does not parse as a tsconfig, ${failure.text}` });
            },
            catch: (cause) => ({ sourceProject: name, file, message: `does not parse as a tsconfig, ${Error.isError(cause) ? cause.message : Formatter.format(cause)}` }),
        }).pipe(Result.flatMap(Function.identity));
    },
    exclude: (treeRoot: string, entry: { readonly name: string; readonly root: string; readonly file: string; readonly parsed: ParsedCommandLine; readonly raw: TsConfigRaw; readonly isSolution: boolean }): readonly ConformanceViolation[] =>
        Array.match(entry.raw.exclude ?? [], {
            onEmpty: Array.empty<ConformanceViolation>,
            onNonEmpty: (exclude) => {
                const { outDir, declarationDir, noEmit } = entry.parsed.options;
                const normalized = exclude.map((pattern) => normalizePath(resolve(treeRoot, entry.root, pattern.replace(/\/\*\*$/u, ''))));
                const defaults = new Set([...TS_DEFAULT_EXCLUDES.map((folder) => normalizePath(resolve(treeRoot, entry.root, folder))), ...Array.filter([outDir, declarationDir], Predicate.isNotUndefined).map((folder) => normalizePath(resolve(treeRoot, folder)))]);
                return [
                    ...(normalized.every((item) => defaults.has(item)) ? [{ sourceProject: entry.name, file: entry.file, message: 'exclude restates TypeScript default excludes, drop it' }] : []),
                    ...(noEmit !== true && outDir !== undefined && !entry.isSolution && !normalized.includes(normalizePath(resolve(treeRoot, outDir))) ? [{ sourceProject: entry.name, file: entry.file, message: 'exclude on an emitting config must include outDir' }] : []),
                ];
            },
        }),
    strictConfig: (api: API, entry: { readonly name: string; readonly file: string; readonly fullPath: string; readonly raw: TsConfigRaw; readonly parsed: ParsedCommandLine }): readonly ConformanceViolation[] => {
        const { name, file, fullPath, raw, parsed } = entry;
        const rawOptions = raw.compilerOptions ?? {};
        const inherited = Option.fromUndefinedOr(raw.extends).pipe(
            Result.fromOption(Function.constVoid),
            Result.flatMap((base) => parseOptionsRecord(api, { extends: base }, dirname(fullPath))),
        );
        return [
            ...(rawOptions['composite'] === false ? [{ sourceProject: name, file, message: 'sets "composite": false, omit it or set "noEmit": true' }] : []),
            ...('paths' in rawOptions ? [{ sourceProject: name, file, message: 'declares compilerOptions.paths, resolve package subpaths through package.json instead' }] : []),
            ...(raw.files === undefined && raw.include?.length === 1 && raw.include[0] === '**/*' ? [{ sourceProject: name, file, message: 'states redundant include: ["**/*"], drop it' }] : []),
            ...Record.toEntries(rawOptions).flatMap(([key, value]) => {
                const redundantInherited =
                    Result.isSuccess(inherited) &&
                    inherited.success[key] !== undefined &&
                    parseOptionsRecord(api, { extends: raw.extends, compilerOptions: { [key]: value } }, dirname(fullPath)).pipe(
                        Result.getSuccess,
                        Option.exists((withOptions) => sameJson(inherited.success[key], withOptions[key])),
                    );
                const redundantDefault = TS_DEFAULT_OPTIONS[key]?.(value, parsed.options) ?? false;
                return redundantInherited || redundantDefault ? [{ sourceProject: name, file, message: `states redundant compilerOptions.${key}, drop it` }] : [];
            }),
            ...(collectStrings([raw.include, raw.exclude, raw.files, rawOptions['paths']]).some((item) => FORBIDDEN_PATH_REF.test(item)) ? [{ sourceProject: name, file, message: 'references forbidden src/ or index.ts path' }] : []),
        ];
    },
    strictManifest: (entry: { readonly name: string; readonly root: string; readonly file: string; readonly manifest: PackageManifest; readonly targets: Record.ReadonlyRecord<string, unknown> }, concreteConfigs: readonly { readonly parsed: ParsedCommandLine }[]): readonly ConformanceViolation[] => {
        const { name, root, file, manifest, targets } = entry;
        const webConcept = WEB_CONCEPT_ROOT.exec(root)?.groups?.['concept'];
        const concreteOmitsNode = concreteConfigs.every(({ parsed }) => !(parsed.options.types ?? []).includes('node'));
        const hasNodeCodegen = [...Record.toEntries(manifest.nx?.targets ?? {}), ...Record.toEntries(targets)].some(([targetName, configuration]) => (targetName === 'codegen' || targetName.startsWith('codegen--')) && extractTargetCommands(configuration).some((cmd) => NODE_CODEGEN.test(cmd)));
        const hasTypesNodeDev = '@types/node' in (manifest.devDependencies ?? {});
        const hasTypesNodeAny = hasTypesNodeDev || '@types/node' in (manifest.dependencies ?? {});
        return [
            ...(webConcept !== undefined && manifest.name !== undefined && manifest.name !== `@rasm/web-${webConcept}` ? [{ sourceProject: name, file, message: `must be named @rasm/web-${webConcept} under ${root}` }] : []),
            ...Match.value(manifest.description).pipe(
                Match.when(
                    (text): text is string => Predicate.isString(text) && text.trim().length > 0,
                    (text) => [
                        ...(/\.\s*$/u.test(text) ? [{ sourceProject: name, file, message: 'description must not end with a period' }] : []),
                        ...(/\balone\b/iu.test(text) ? [{ sourceProject: name, file, message: 'description must not use "alone"' }] : []),
                        ...(ARTICLE_OPENER.test(text.trimStart()) ? [{ sourceProject: name, file, message: 'description must not open with an article' }] : []),
                    ],
                ),
                Match.orElse(() => [{ sourceProject: name, file, message: 'omits package description' }]),
            ),
            ...(concreteConfigs.length > 0 && hasTypesNodeDev && concreteOmitsNode && !hasNodeCodegen ? [{ sourceProject: name, file, message: "omits 'node' from every concrete tsconfig and runs no node/tsdown codegen, drop @types/node from devDependencies" }] : []),
            ...(concreteConfigs.length > 0 && !hasTypesNodeAny && !concreteOmitsNode ? [{ sourceProject: name, file, message: "uses 'node' in tsconfig compilerOptions.types without @types/node in devDependencies" }] : []),
            ...(collectStrings([manifest.exports, manifest.imports, manifest.publishConfig, manifest.main, manifest.module, manifest.types, manifest.typings, manifest.bin, manifest.files, manifest.sideEffects]).some((item) => FORBIDDEN_PATH_REF.test(item))
                ? [{ sourceProject: name, file, message: 'references forbidden src/ or index.ts path' }]
                : []),
            ...Record.toEntries(manifest.nx?.targets ?? {}).flatMap(([targetName, configuration]) => (extractTargetCommands(configuration).some((cmd) => MULTI_COMMAND.test(cmd)) ? [{ sourceProject: name, file, message: `nx.targets.${targetName} contains a multi-command shell string` }] : [])),
        ];
    },
    strictExportsAndPublish: (entry: { readonly name: string; readonly file: string; readonly manifest: PackageManifest }, hasTsconfig: boolean): readonly ConformanceViolation[] => {
        const { name, file, manifest } = entry;
        const exportsRecord = isPlainRecord(manifest.exports) ? manifest.exports : undefined;
        const pubExportsRecord = isPlainRecord(manifest.publishConfig?.exports) ? manifest.publishConfig.exports : undefined;
        const importsRecord = isPlainRecord(manifest.imports) ? manifest.imports : undefined;
        const pubImportsRecord = isPlainRecord(manifest.publishConfig?.imports) ? manifest.publishConfig.imports : undefined;
        const isPrebuiltWasm = !hasTsconfig && exportsRecord !== undefined && Record.toEntries(exportsRecord).some(([key, target]) => key === './dist/*.wasm' || key === './dist/*.json' || (isPlainRecord(target) && Predicate.isString(target['default']) && target['default'].endsWith('.mjs')));
        const nonManifestExportCount = exportsRecord === undefined ? 0 : Record.keys(exportsRecord).filter((key) => key !== './package.json').length;
        return [
            ...(exportsRecord !== undefined && exportsRecord['./package.json'] !== './package.json' ? [{ sourceProject: name, file, message: 'exports must expose "./package.json": "./package.json"' }] : []),
            ...(pubExportsRecord !== undefined && pubExportsRecord['./package.json'] !== './package.json' ? [{ sourceProject: name, file, message: 'publishConfig.exports must expose "./package.json": "./package.json"' }] : []),
            ...(exportsRecord === undefined
                ? []
                : Record.toEntries(exportsRecord).flatMap(([key, target]) => {
                      const valid = isPrebuiltWasm
                          ? Match.value(key).pipe(
                                Match.when('./package.json', () => target === './package.json'),
                                Match.when(Match.is('./dist/*.json', './dist/*.wasm'), () => target === key),
                                Match.orElse(() => isPlainRecord(target) && Record.keys(target).length === 2 && Predicate.isString(target['types']) && /^\.\/dist\/.+\.d\.mts$/u.test(target['types']) && Predicate.isString(target['default']) && /^\.\/dist\/.+\.mjs$/u.test(target['default'])),
                            )
                          : Match.value(key).pipe(
                                Match.when(isPassthroughExport, () => target === key),
                                Match.when('.', () => target === './plugin.ts' || (nonManifestExportCount === 1 && Predicate.isString(target) && /^\.\/(?!index\.ts$)[^/*]+\.ts$/u.test(target))),
                                Match.when('./executors/*/executor', () => manifest.executors !== undefined && target === './executors/*/executor.ts'),
                                Match.when('./generators/*/generator', () => manifest.generators !== undefined && target === './generators/*/generator.ts'),
                                Match.orElse(() => (/^\.\/[^*]+$/u.test(key) && Predicate.isString(target) ? target === `${key}.ts` : /^\.\/[^*]+$/u.test(key) && isConditionalSubpath(key, target))),
                            );
                      return valid ? [] : [{ sourceProject: name, file, message: `export ${Formatter.formatJson(key)} violates closed 1:1 exports` }];
                  })),
            ...(manifest.publishConfig !== undefined && hasTsconfig && exportsRecord !== undefined && pubExportsRecord === undefined ? [{ sourceProject: name, file, message: 'publishConfig must define exports matching manifest exports' }] : []),
            ...(pubExportsRecord !== undefined && importsRecord !== undefined && pubImportsRecord === undefined ? [{ sourceProject: name, file, message: 'publishConfig must define imports matching manifest imports' }] : []),
            ...(exportsRecord !== undefined && pubExportsRecord !== undefined
                ? Record.toEntries(exportsRecord).flatMap(([key, target]) => {
                      const published = pubExportsRecord[key];
                      const valid =
                          published === undefined ||
                          Match.value(key).pipe(
                              Match.when(isPassthroughExport, () => published === target),
                              Match.orElse(() =>
                                  Predicate.isString(target)
                                      ? target.endsWith('.ts') && published === toDistJs(target)
                                      : isConditionalSubpath(key, target) && isPlainRecord(published) && Record.keys(target).length === Record.keys(published).length && Record.toEntries(target).every(([condition, path]) => published[condition] === toDistJs(path)),
                              ),
                          );
                      return valid ? [] : [{ sourceProject: name, file, message: `publishConfig.exports[${Formatter.formatJson(key)}] does not match exports` }];
                  })
                : []),
            ...(importsRecord !== undefined && pubImportsRecord !== undefined
                ? Record.toEntries(importsRecord).flatMap(([key, target]) => {
                      const published = pubImportsRecord[key];
                      const valid =
                          published === undefined ||
                          Match.value(target).pipe(
                              Match.when(Predicate.isString, (value) => (key === '#/*' && value === './*.ts' ? published === './dist/*.js' : !value.endsWith('.ts') && published === value)),
                              Match.when(isPlainRecord, (record) => sameJson(record, published)),
                              Match.orElse(() => false),
                          );
                      return valid ? [] : [{ sourceProject: name, file, message: `publishConfig.imports[${Formatter.formatJson(key)}] does not match imports` }];
                  })
                : []),
        ];
    },
    strictDocs: (tree: Tree): readonly ConformanceViolation[] =>
        Array.match(
            tree.children('docs/typescript').filter((entry) => entry.endsWith('.md')),
            {
                onEmpty: Array.empty<ConformanceViolation>,
                onNonEmpty: (docEntries) =>
                    Option.fromNullishOr(tree.read('docs/TypeScript.md', 'utf-8')).pipe(
                        Option.match({
                            onNone: () => [{ file: 'docs/TypeScript.md', message: 'missing docs/TypeScript.md index for docs/typescript guides' }],
                            onSome: (content) => docEntries.filter((entry) => !new RegExp(`\\]\\((?:\\.\\/)?(?:docs\\/)?typescript\\/${RegExp.escape(entry)}(?:#[^)]*)?\\)`, 'u').test(content)).map((entry) => ({ file: 'docs/TypeScript.md', message: `does not link docs/typescript/${entry}` })),
                        }),
                    ),
            },
        ),
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule<{ readonly strict?: boolean } | undefined>({
    name: 'workspace',
    category: 'reliability',
    description: 'Validates nx.json schema, Nx package group version alignment, tag and metadata hygiene, package entry points and collections, tsconfig outDir and exclude, and release project selection.',
    implementation: ({ tree, projectGraph, fileMapCache, ruleOptions }) =>
        Effect.gen(function* () {
            const strict = ruleOptions?.strict ?? false;
            const nxJson = readNxJson(tree) ?? {};
            const { error, nxReleaseConfig } = yield* Effect.tryPromise({
                try: () => createNxReleaseConfig(projectGraph, fileMapCache.fileMap.projectFileMap, nxJson.release),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to resolve nx.json release configuration'),
            });
            const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: tree.root })));
            const nodes = Record.values(projectGraph.nodes);
            const selected = new Set(Record.values(nxReleaseConfig?.groups ?? {}).flatMap(({ projects }) => projects));
            const installed = pipe(
                Record.values(projectGraph.externalNodes ?? {}),
                Array.filter(({ type, data }) => type === 'npm' && ALIGNED_PACKAGES.has(data.packageName)),
                Array.groupBy(({ data }) => data.version),
                Record.collect((version, held) => `${version} (${Array.dedupe(held.map(({ data }) => data.packageName)).join(', ')})`),
            );
            const [configs, configFailures] = Array.separate(
                nodes.flatMap(({ name, data: { root } }) =>
                    tree
                        .children(root)
                        .filter((entry) => TSCONFIG_FILE.test(entry))
                        .map((entry) => check.tsconfig({ treeRoot: tree.root, api, name, root, entry })),
                ),
            );
            const configsByProject = Array.groupBy(configs, Struct.get('name'));
            const producedByProject = new Map(
                nodes.map((node) => [
                    node.name,
                    [
                        ...(configsByProject[node.name] ?? []).flatMap(
                            ({
                                parsed: {
                                    options: { outDir },
                                },
                            }) => Array.fromNullishOr(outDir).map((folder) => normalizePath(relative(tree.root, folder))),
                        ),
                        ...Record.keys(node.data.targets ?? {}).flatMap((target) => getOutputsForTargetAndConfiguration({ project: node.name, target }, {}, node)),
                    ],
                ]),
            );
            const [manifests, manifestFailures] = Array.separate(
                nodes
                    .map(({ name, data: { root, targets = {} } }) => ({ name, root, file: joinPathFragments(root, 'package.json'), targets }))
                    .filter(({ file }) => tree.exists(file))
                    .map(({ name, root, file, targets }) =>
                        readJson(tree, file, PackageManifest).pipe(
                            Result.mapError((reason) => ({ sourceProject: name, file, message: `does not parse as a package manifest, ${reason}` })),
                            Result.map((manifest) => ({ name, root, file, manifest, targets })),
                        ),
                    ),
            );
            const subpaths = manifests.flatMap(({ name, file, manifest }) =>
                (['exports', 'imports'] as const).flatMap((field) =>
                    Option.toArray(Option.all({ stated: Option.liftPredicate(manifest[field], Predicate.isReadonlyObject), published: Option.liftPredicate(manifest.publishConfig?.[field], Predicate.isReadonlyObject) })).map(({ stated, published }) => ({
                        name,
                        file,
                        field,
                        disagreeing: new Set(Record.keys(stated)).symmetricDifference(new Set(Record.keys(published))),
                    })),
                ),
            );
            const collections = manifests.flatMap(({ name, root, manifest }) => COLLECTION_FIELDS.flatMap((field) => Array.fromNullishOr(manifest[field]).map((entry) => ({ name, field, file: joinPathFragments(root, entry) }))));
            const violations: ConformanceViolation[] = [
                ...(VALIDATE_NX(nxJson) ? [] : [{ file: 'nx.json', message: NX_VALIDATOR.errorsText(VALIDATE_NX.errors, { dataVar: 'nx.json' }) }]),
                ...(installed.length > 1 ? [{ workspaceViolation: true, message: `Installs nx and its migration group at ${installed.join('; ')}, move each to one version` }] : []),
                ...nodes.flatMap(({ name, data: { tags = [] } }) => tags.filter((tag) => FABRICATED_TAG.test(tag)).map((tag) => ({ sourceProject: name, message: `carries fabricated tag ${tag}, move it to project metadata instead` }))),
                ...Array.filterMap(nodes, ({ name, data: { metadata = {} } }) => Result.flip(Schema.decodeUnknownResult(Metadata, { errors: 'all' })(metadata)).pipe(Result.map(({ message }) => ({ sourceProject: name, message: `states invalid metadata, ${message}` })))),
                ...configFailures,
                ...manifestFailures,
                ...configs.flatMap((entry) => check.exclude(tree.root, entry)),
                ...Array.dedupe(
                    configs.flatMap(
                        ({
                            name,
                            parsed: {
                                options: { outDir },
                            },
                        }) => Array.fromNullishOr(outDir).map((folder) => ({ sourceProject: name, file: normalizePath(relative(tree.root, join(folder, 'package.json'))) })),
                    ),
                )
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
                        .filter((target) => !tree.exists(target) && !(producedByProject.get(name) ?? []).some((output) => paths.isContained(posix.relative(output, target))))
                        .map((target) => ({ sourceProject: name, file, message: `exports names missing file ${target}` })),
                ),
                ...collections.filter(({ file }) => !tree.exists(file)).map(({ name, field, file }) => ({ sourceProject: name, file, message: `${field} names a missing collection` })),
                ...collections
                    .flatMap(({ name, field, file }) =>
                        Result.match(readJson(tree, file, CollectionManifest), {
                            onFailure: Array.empty,
                            onSuccess: (parsed) =>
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
                ...(strict
                    ? [
                          ...configs.flatMap((entry) => check.strictConfig(api, entry)),
                          ...manifests.flatMap((entry) =>
                              check.strictManifest(
                                  entry,
                                  (configsByProject[entry.name] ?? []).filter(({ isConcrete }) => isConcrete),
                              ),
                          ),
                          ...manifests.flatMap((entry) => check.strictExportsAndPublish(entry, (configsByProject[entry.name] ?? []).length > 0)),
                          ...check.strictDocs(tree),
                      ]
                    : []),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.scoped, Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
