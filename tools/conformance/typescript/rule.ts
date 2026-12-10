import { dirname, join, posix, resolve } from 'node:path';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, joinPathFragments, normalizePath, parseJson, type ProjectGraphProjectNode, type Tree } from '@nx/devkit';
import { paths } from '@rasm/nx/workspace/paths';
import { API, type CompilerOptions, ModuleKind, type ParsedCommandLine, ScriptTarget } from '@typescript/native/async';
import { Array, Effect, Equal, Formatter, Function, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TSCONFIG_FILE = /^tsconfig(?:\..+)?\.json$/u;
const TS_DEFAULT_EXCLUDES = ['node_modules', 'bower_components', 'jspm_packages'] as const;
const PASSTHROUGH_EXPORTS = new Set(['./package.json', './tsconfig.base.json', './executors.json', './generators.json', './*.css', './**/*.css']);
const FORBIDDEN_PATH_REF = /(?:^|\/)(?:src|internal)(?:\/|$)|(?:^|\/)index\.ts$/u;
const ARTICLE_OPENER = /^(?:a|an|the)\s/iu;
const NODE_CODEGEN = /\b(?:node|tsdown)\b/u;
const WEB_CONCEPT_ROOT = /^libs\/typescript\/web\/(?<concept>[^/]+)$/u;
const SOURCE_EXPORT = /^\.\/(?<stem>.+)\.(?<ext>[cm]?ts|tsx)$/u;
const ALLOWED_DEP_SPECIFIER = /^(?:catalog:|workspace:|link:|file:)/u;
const LEGACY_ENTRY_FIELDS = ['main', 'module', 'types', 'typings'] as const;
const STRICT_SUB_OPTIONS = ['alwaysStrict', 'noImplicitAny', 'noImplicitThis', 'strictBindCallApply', 'strictFunctionTypes', 'strictNullChecks', 'strictPropertyInitialization', 'useUnknownInCatchVariables'] as const;
const DEP_FIELDS = ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] as const;
const DIST_EXT: Record.ReadonlyRecord<string, string> = { ts: 'js', tsx: 'js', mts: 'mjs', cts: 'cjs' };

// --- [MODELS] --------------------------------------------------------------------------

const StringMap = Schema.Record(Schema.String, Schema.String);

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        description: Schema.optionalKey(Schema.String),
        type: Schema.optionalKey(Schema.String),
        ...Struct.Record(LEGACY_ENTRY_FIELDS, Schema.optionalKey(Schema.String)),
        scripts: Schema.optionalKey(StringMap),
        bin: Schema.optionalKey(Schema.Unknown),
        files: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        sideEffects: Schema.Union([Schema.Boolean, Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
        exports: Schema.optionalKey(Schema.Unknown),
        imports: Schema.optionalKey(Schema.Unknown),
        publishConfig: Schema.Struct({ exports: Schema.optionalKey(Schema.Unknown), imports: Schema.optionalKey(Schema.Unknown) }).pipe(Schema.optionalKey),
        executors: Schema.optionalKey(Schema.String),
        generators: Schema.optionalKey(Schema.String),
        ...Struct.Record(DEP_FIELDS, Schema.optionalKey(StringMap)),
        nx: Schema.Struct({ targets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) }).pipe(Schema.optionalKey),
    }),
) {}

const CompilerOptionsRecord = Schema.Record(Schema.String, Schema.Unknown);

class TsConfigRaw extends Schema.Opaque<TsConfigRaw>()(
    Schema.Struct({
        extends: Schema.Union([Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
        files: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        exclude: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        compilerOptions: Schema.optionalKey(CompilerOptionsRecord),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const lower = (value: unknown): unknown => (Predicate.isString(value) ? value.toLowerCase() : value);

const TS_DEFAULT_OPTIONS: Record.ReadonlyRecord<string, (value: unknown, effective: CompilerOptions) => boolean> = {
    strict: (value) => value === true,
    ...Struct.Record(STRICT_SUB_OPTIONS, (value: unknown, effective: CompilerOptions) => value === true && effective.strict !== false),
    esModuleInterop: (value) => value === true,
    allowSyntheticDefaultImports: (value) => value === true,
    isolatedModules: (value, effective) => value === true && effective.verbatimModuleSyntax === true,
    declaration: (value, effective) => value === true && effective.composite === true,
    incremental: (value, effective) => value === true && effective.composite === true,
    moduleResolution: (value, effective) => (lower(value) === 'nodenext' && effective.module === ModuleKind.NodeNext) || (lower(value) === 'bundler' && effective.module === ModuleKind.Preserve),
    moduleDetection: (value, effective) => lower(value) === 'auto' || (lower(value) === 'force' && (effective.module === ModuleKind.NodeNext || effective.module === ModuleKind.Preserve)),
    resolveJsonModule: (value, effective) => value === true && (effective.module === ModuleKind.NodeNext || effective.module === ModuleKind.Preserve),
    useDefineForClassFields: (value, effective) => value === true && (effective.target ?? ScriptTarget.ESNext) >= ScriptTarget.ES2022,
    declarationMap: (value) => value === false,
    allowJs: (value) => value === false,
    checkJs: (value) => value === false,
};

const isPlainRecord = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isReadonlyObject(value) && !Array.isArray(value);

const collectStrings = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (text) => [text]),
        Match.when(
            (held: unknown): held is readonly unknown[] => Array.isArray(held),
            (items) => items.flatMap(collectStrings),
        ),
        Match.when(Predicate.isReadonlyObject, (record) => Record.values(record).flatMap(collectStrings)),
        Match.orElse(Array.empty<string>),
    );

const toDistPath = (sourcePath: string): Option.Option<string> =>
    Option.fromNullishOr(SOURCE_EXPORT.exec(sourcePath)?.groups).pipe(
        Option.flatMap(({ stem, ext }) => Option.all({ stem: Option.fromUndefinedOr(stem), mapped: Option.flatMap(Option.fromUndefinedOr(ext), (key) => Record.get(DIST_EXT, key)) })),
        Option.map(({ stem, mapped }) => `./dist/${stem}.${mapped}`),
    );

const isPassthroughExport = (key: string): boolean => PASSTHROUGH_EXPORTS.has(key) || /^\.\/[^*]+\.css$/u.test(key);

const isConditionalSubpath = (subpath: string, target: unknown): target is Record.ReadonlyRecord<string, string> => {
    const prefix = `${subpath}/`;
    return isPlainRecord(target) && Record.keys(target).length > 0 && Record.values(target).every((entry) => Predicate.isString(entry) && entry.startsWith(prefix) && Option.isSome(toDistPath(entry)) && !entry.slice(prefix.length).includes('/'));
};

const check = {
    tsconfig: (
        treeRoot: string,
        entry: {
            readonly name: string;
            readonly root: string;
            readonly file: string;
            readonly raw: TsConfigRaw;
            readonly parsed: ParsedCommandLine;
            readonly isSolution: boolean;
            readonly effectiveOptions: Record.ReadonlyRecord<string, unknown>;
            readonly inheritedOptions: Option.Option<Record.ReadonlyRecord<string, unknown>>;
        },
    ): readonly ConformanceViolation[] => {
        const { name, file, raw, parsed, isSolution, effectiveOptions, inheritedOptions } = entry;
        const rawOptions = raw.compilerOptions ?? {};
        const { outDir, declarationDir, noEmit } = parsed.options;
        const configDir = dirname(resolve(treeRoot, file));
        const normalizedOutDir = Option.map(Option.fromUndefinedOr(outDir), (folder) => normalizePath(resolve(treeRoot, folder)));
        return [
            ...Option.fromUndefinedOr(raw.exclude).pipe(
                Option.match({
                    onNone: Array.empty<ConformanceViolation>,
                    onSome: (exclude) => {
                        const normalized = exclude.map((pattern) => normalizePath(resolve(configDir, pattern.replaceAll('${configDir}', configDir).replace(/\/\*\*$/u, ''))));
                        const defaults = new Set([...TS_DEFAULT_EXCLUDES.map((folder) => normalizePath(resolve(configDir, folder))), ...Option.toArray(normalizedOutDir), ...Array.fromNullishOr(declarationDir).map((folder) => normalizePath(resolve(treeRoot, folder)))]);
                        return [
                            ...(normalized.length > 0 && normalized.every((item) => defaults.has(item)) ? [{ sourceProject: name, file, message: 'exclude restates TypeScript default excludes, drop it' }] : []),
                            ...(noEmit !== true && !isSolution && Option.exists(normalizedOutDir, (dir) => !normalized.includes(dir)) ? [{ sourceProject: name, file, message: 'exclude on an emitting config must include outDir' }] : []),
                        ];
                    },
                }),
            ),
            ...(rawOptions['composite'] === false ? [{ sourceProject: name, file, message: 'sets "composite": false, omit it or set "noEmit": true' }] : []),
            ...('paths' in rawOptions ? [{ sourceProject: name, file, message: 'declares compilerOptions.paths, resolve package subpaths through package.json instead' }] : []),
            ...(raw.files === undefined && raw.include?.length === 1 && raw.include[0] === '**/*' ? [{ sourceProject: name, file, message: 'states redundant include: ["**/*"], drop it' }] : []),
            ...Record.toEntries(rawOptions)
                .filter(([key, value]) =>
                    Option.flatMap(inheritedOptions, (inherited) => Option.fromUndefinedOr(inherited[key])).pipe(
                        Option.match({
                            onSome: (base) => Equal.equals(base, effectiveOptions[key]),
                            onNone: () => TS_DEFAULT_OPTIONS[key]?.(value, parsed.options) ?? false,
                        }),
                    ),
                )
                .map(([key]) => ({ sourceProject: name, file, message: `states redundant compilerOptions.${key}, drop it` })),
            ...(collectStrings([raw.include, raw.exclude, raw.files, rawOptions['paths'], rawOptions['rootDir']]).some((item) => FORBIDDEN_PATH_REF.test(item)) ? [{ sourceProject: name, file, message: 'references forbidden src/, internal/, or index.ts path' }] : []),
        ];
    },
    manifest: (tree: Tree, entry: { readonly node: ProjectGraphProjectNode; readonly file: string; readonly manifest: PackageManifest }, concreteConfigs: readonly { readonly parsed: ParsedCommandLine }[]): readonly ConformanceViolation[] => {
        const {
            node: {
                name,
                data: { root, targets = {} },
            },
            file,
            manifest,
        } = entry;
        const isRoot = root === '.';
        const webConcept = WEB_CONCEPT_ROOT.exec(root)?.groups?.['concept'];
        const concreteOmitsNode = concreteConfigs.every(({ parsed }) => !(parsed.options.types ?? []).includes('node'));
        const hasNodeCodegen = [...Record.toEntries(manifest.nx?.targets ?? {}), ...Record.toEntries(targets)]
            .filter(([targetName]) => targetName === 'codegen' || targetName.startsWith('codegen--'))
            .flatMap(([, cfg]) => (isPlainRecord(cfg) ? collectStrings([cfg['command'], cfg['options'], cfg['configurations']]) : []))
            .some((cmd) => NODE_CODEGEN.test(cmd));
        const hasTypesNodeDev = '@types/node' in (manifest.devDependencies ?? {});
        const hasTypesNodeAny = hasTypesNodeDev || '@types/node' in (manifest.dependencies ?? {});
        return [
            ...(!isRoot && manifest.type !== 'module' ? [{ sourceProject: name, file, message: 'must set "type": "module"' }] : []),
            ...(!isRoot && manifest.scripts !== undefined && Record.keys(manifest.scripts).length > 0 ? [{ sourceProject: name, file, message: 'must not declare package.json scripts, infer targets through Nx plugins instead' }] : []),
            ...(!isRoot && tree.exists(joinPathFragments(root, 'project.json')) ? [{ sourceProject: name, file, message: 'must not carry a sibling project.json alongside package.json' }] : []),
            ...LEGACY_ENTRY_FIELDS.filter((field) => manifest[field] !== undefined).map((field) => ({ sourceProject: name, file, message: `must omit legacy ${field} field, expose entry points through exports` })),
            ...(root.startsWith('libs/typescript/') && manifest.sideEffects === undefined ? [{ sourceProject: name, file, message: 'must declare sideEffects in libs/typescript/ package manifest' }] : []),
            ...DEP_FIELDS.flatMap((field) =>
                Record.toEntries(manifest[field] ?? {})
                    .filter(([, specifier]) => !ALLOWED_DEP_SPECIFIER.test(specifier))
                    .map(([dep, specifier]) => ({ sourceProject: name, file, message: `${field}.${dep} must use catalog: or workspace: specifier instead of ${Formatter.formatJson(specifier)}` })),
            ),
            ...(webConcept !== undefined && manifest.name !== undefined && manifest.name !== `@rasm/web-${webConcept}` ? [{ sourceProject: name, file, message: `must be named @rasm/web-${webConcept} under ${root}` }] : []),
            ...Match.value(manifest.description).pipe(
                Match.when(
                    (text): text is string => Predicate.isString(text) && text.trim().length > 0,
                    (text) => [...(/\.\s*$/u.test(text) ? [{ sourceProject: name, file, message: 'description must not end with a period' }] : []), ...(ARTICLE_OPENER.test(text.trimStart()) ? [{ sourceProject: name, file, message: 'description must not open with an article' }] : [])],
                ),
                Match.orElse(() => [{ sourceProject: name, file, message: 'omits package description' }]),
            ),
            ...(concreteConfigs.length > 0 && hasTypesNodeDev && concreteOmitsNode && !hasNodeCodegen ? [{ sourceProject: name, file, message: "omits 'node' from every concrete tsconfig and runs no node/tsdown codegen, drop @types/node from devDependencies" }] : []),
            ...(concreteConfigs.length > 0 && !hasTypesNodeAny && !concreteOmitsNode ? [{ sourceProject: name, file, message: "uses 'node' in tsconfig compilerOptions.types without @types/node in devDependencies" }] : []),
            ...(collectStrings([manifest.exports, manifest.imports, manifest.publishConfig, manifest.bin, manifest.files, manifest.sideEffects]).some((item) => FORBIDDEN_PATH_REF.test(item)) ? [{ sourceProject: name, file, message: 'references forbidden src/, internal/, or index.ts path' }] : []),
        ];
    },
    exports: (tree: Tree, entry: { readonly node: ProjectGraphProjectNode; readonly file: string; readonly manifest: PackageManifest }, options: { readonly hasTsconfig: boolean; readonly produced: readonly string[] }): readonly ConformanceViolation[] => {
        const {
            node: {
                name,
                data: { root },
            },
            file,
            manifest,
        } = entry;
        const { hasTsconfig, produced } = options;
        const exportsRecord = isPlainRecord(manifest.exports) ? manifest.exports : undefined;
        const isPrebuiltWasm = !hasTsconfig && exportsRecord !== undefined && Record.toEntries(exportsRecord).some(([key, target]) => key === './dist/*.wasm' || key === './dist/*.json' || (isPlainRecord(target) && Predicate.isString(target['default']) && target['default'].endsWith('.mjs')));
        const exportKeys = exportsRecord === undefined ? [] : Record.keys(exportsRecord);
        const nonManifestExportCount = exportKeys.filter((key) => key !== './package.json').length;
        const codeExportKeys = exportKeys.filter((key) => !isPassthroughExport(key));
        return [
            ...collectStrings(manifest.exports)
                .filter((target) => !target.includes('*'))
                .map((target) => joinPathFragments(root, target))
                .filter((target) => !tree.exists(target) && !produced.some((output) => paths.isContained(posix.relative(output, target))))
                .map((target) => ({ sourceProject: name, file, message: `exports names missing file ${target}` })),
            ...(manifest.exports !== undefined && exportsRecord?.['./package.json'] !== './package.json' ? [{ sourceProject: name, file, message: 'exports must expose "./package.json": "./package.json"' }] : []),
            ...(Array.window(codeExportKeys, 2).some(([prev, next]) => prev > next) ? [{ sourceProject: name, file, message: 'exports keys must be sorted alphabetically' }] : []),
            ...(exportKeys.includes('./package.json') && exportKeys.at(-1) !== './package.json' ? [{ sourceProject: name, file, message: 'exports must place "./package.json" last' }] : []),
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
                                Match.when('.', () => target === './plugin.ts' || (nonManifestExportCount === 1 && Predicate.isString(target) && /^\.\/(?!index\.ts$)[^/*]+\.(?:[cm]?ts|tsx)$/u.test(target))),
                                Match.when('./executors/*/executor', () => manifest.executors !== undefined && target === './executors/*/executor.ts'),
                                Match.when('./generators/*/generator', () => manifest.generators !== undefined && target === './generators/*/generator.ts'),
                                Match.orElse(() => /^\.\/[^*]+$/u.test(key) && (Predicate.isString(target) ? SOURCE_EXPORT.exec(target)?.groups?.['stem'] === key.slice(2) : isConditionalSubpath(key, target))),
                            );
                      return valid ? [] : [{ sourceProject: name, file, message: `export ${Formatter.formatJson(key)} violates closed 1:1 exports` }];
                  })),
        ];
    },
    publishConfig: (entry: { readonly node: ProjectGraphProjectNode; readonly file: string; readonly manifest: PackageManifest }, hasTsconfig: boolean): readonly ConformanceViolation[] => {
        const {
            node: { name },
            file,
            manifest,
        } = entry;
        const exportsRecord = isPlainRecord(manifest.exports) ? manifest.exports : undefined;
        const pubExportsRecord = isPlainRecord(manifest.publishConfig?.exports) ? manifest.publishConfig.exports : undefined;
        const importsRecord = isPlainRecord(manifest.imports) ? manifest.imports : undefined;
        const pubImportsRecord = isPlainRecord(manifest.publishConfig?.imports) ? manifest.publishConfig.imports : undefined;
        return [
            ...(manifest.publishConfig?.exports !== undefined && pubExportsRecord?.['./package.json'] !== './package.json' ? [{ sourceProject: name, file, message: 'publishConfig.exports must expose "./package.json": "./package.json"' }] : []),
            ...(manifest.publishConfig !== undefined && hasTsconfig && exportsRecord !== undefined && pubExportsRecord === undefined ? [{ sourceProject: name, file, message: 'publishConfig must define exports matching manifest exports' }] : []),
            ...(pubExportsRecord !== undefined && importsRecord !== undefined && pubImportsRecord === undefined ? [{ sourceProject: name, file, message: 'publishConfig must define imports matching manifest imports' }] : []),
            ...(
                [
                    ['exports', exportsRecord, pubExportsRecord],
                    ['imports', importsRecord, pubImportsRecord],
                ] as const
            ).flatMap(([field, stated, published]) =>
                stated !== undefined && published !== undefined
                    ? new Set(Record.keys(stated))
                          .symmetricDifference(new Set(Record.keys(published)))
                          .values()
                          .map((subpath) => ({ sourceProject: name, file, message: `${field} and publishConfig.${field} disagree on subpath ${Formatter.formatJson(subpath)}` }))
                          .toArray()
                    : [],
            ),
            ...(exportsRecord !== undefined && pubExportsRecord !== undefined
                ? Record.toEntries(exportsRecord).flatMap(([key, target]) => {
                      const published = pubExportsRecord[key];
                      const valid =
                          published === undefined ||
                          Match.value(key).pipe(
                              Match.when(isPassthroughExport, () => published === target),
                              Match.orElse(() =>
                                  Predicate.isString(target)
                                      ? Option.exists(toDistPath(target), (distPath) => published === distPath)
                                      : isConditionalSubpath(key, target) && isPlainRecord(published) && Record.keys(target).length === Record.keys(published).length && Record.toEntries(target).every(([condition, path]) => Option.exists(toDistPath(path), (distPath) => published[condition] === distPath)),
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
                              Match.when(Predicate.isString, (value) =>
                                  Option.match(toDistPath(value), {
                                      onSome: (distPath) => published === distPath,
                                      onNone: () => !value.endsWith('.ts') && published === value,
                                  }),
                              ),
                              Match.when(isPlainRecord, (record) => Equal.equals(record, published)),
                              Match.orElse(() => false),
                          );
                      return valid ? [] : [{ sourceProject: name, file, message: `publishConfig.imports[${Formatter.formatJson(key)}] does not match imports` }];
                  })
                : []),
        ];
    },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'typescript',
    category: 'consistency',
    description: 'Validates tsconfig hygiene, outDir and exclude invariants, package manifest rules, @types/node parity, and closed 1:1 exports with publishConfig parity.',
    implementation: ({ tree, projectGraph }) =>
        Effect.gen(function* () {
            const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: tree.root })));
            const nodes = Record.values(projectGraph.nodes);
            const tsconfigEntries = nodes.flatMap(({ name, data: { root } }) =>
                tree
                    .children(root)
                    .filter((entry) => TSCONFIG_FILE.test(entry))
                    .map((entry) => ({ name, root, entry, file: joinPathFragments(root, entry), fullPath: join(tree.root, joinPathFragments(root, entry)) })),
            );
            const [configs, configFailures] = yield* Effect.partition(
                tsconfigEntries,
                ({ name, root, entry, file, fullPath }) =>
                    Effect.gen(function* () {
                        const parsed = yield* Effect.tryPromise({ try: () => api.parseConfigFile(fullPath), catch: (cause) => (Error.isError(cause) ? cause.message : Formatter.format(cause)) });
                        const raw = yield* Option.match(Option.fromUndefinedOr(parsed.errors.find((diag) => diag.code !== 18_003)), {
                            onSome: (diag) => Effect.fail(diag.text),
                            onNone: () => Effect.fromResult(Schema.decodeResult(TsConfigRaw)(parsed.raw ?? {}).pipe(Result.mapError((cause) => cause.message))),
                        });
                        const effectiveOptions = Schema.decodeUnknownOption(CompilerOptionsRecord)(parsed.options).pipe(Option.getOrElse(() => ({})));
                        const inheritedOptions = yield* Effect.when(
                            Effect.tryPromise({
                                try: () => api.parseJsonConfigFileContent({ extends: raw.extends }, { configDirectory: dirname(fullPath) }),
                                catch: Function.constVoid,
                            }).pipe(
                                Effect.map((base) => Schema.decodeUnknownOption(CompilerOptionsRecord)(base.options)),
                                Effect.orElseSucceed(Option.none<Record.ReadonlyRecord<string, unknown>>),
                            ),
                            Effect.succeed(raw.extends !== undefined && Record.keys(raw.compilerOptions ?? {}).length > 0),
                        ).pipe(Effect.map(Option.flatten));
                        const isSolution = raw.files?.length === 0 && (raw.include === undefined || raw.include.length === 0);
                        return { name, root, file, parsed, raw, effectiveOptions, inheritedOptions, isSolution, isConcrete: entry !== 'tsconfig.base.json' && !isSolution };
                    }).pipe(Effect.mapError((reason) => ({ sourceProject: name, file, message: `does not parse as a tsconfig, ${reason}` }))),
                { concurrency: 'unbounded' },
            );
            const configsByProject = Array.groupBy(configs, Struct.get('name'));
            const [manifests, manifestFailures] = Array.separate(
                nodes.flatMap((node) => {
                    const file = joinPathFragments(node.data.root, 'package.json');
                    return Option.fromNullishOr(tree.read(file, 'utf-8')).pipe(
                        Option.map((text) =>
                            Result.try({ try: (): unknown => parseJson(text), catch: (cause) => (Error.isError(cause) ? cause.message : Formatter.format(cause)) }).pipe(
                                Result.flatMap((parsed) => Schema.decodeUnknownResult(PackageManifest)(parsed).pipe(Result.mapError((cause) => cause.message))),
                                Result.mapError((reason) => ({ sourceProject: node.name, file, message: `does not parse as a package manifest, ${reason}` })),
                                Result.map((manifest) => ({ node, file, manifest })),
                            ),
                        ),
                        Option.toArray,
                    );
                }),
            );
            const violations: ConformanceViolation[] = [
                ...configFailures,
                ...manifestFailures,
                ...configs.flatMap((entry) => check.tsconfig(tree.root, entry)),
                ...Array.dedupe(
                    configs.flatMap(({ name, root, parsed: { options } }) =>
                        Array.fromNullishOr(options.outDir)
                            .map((folder) => ({ outDirRel: paths.relativize(tree.root, folder), folder }))
                            .filter(({ outDirRel }) => outDirRel !== paths.normalizeRoot(root))
                            .map(({ folder }) => ({ sourceProject: name, file: paths.relativize(tree.root, join(folder, 'package.json')) })),
                    ),
                )
                    .filter(({ file }) => tree.exists(file))
                    .map((found) => ({ ...found, message: 'sits in an outDir, where it breaks Node ESM package resolution' })),
                ...manifests.flatMap((entry) => {
                    const projectConfigs = configsByProject[entry.node.name] ?? [];
                    const produced = [
                        ...projectConfigs.flatMap(({ parsed: { options } }) => Array.fromNullishOr(options.outDir).map((folder) => paths.relativize(tree.root, folder))),
                        ...Record.keys(entry.node.data.targets ?? {}).flatMap((target) => getOutputsForTargetAndConfiguration({ project: entry.node.name, target }, {}, entry.node)),
                    ];
                    return [
                        ...check.manifest(
                            tree,
                            entry,
                            projectConfigs.filter(({ isConcrete }) => isConcrete),
                        ),
                        ...check.exports(tree, entry, { hasTsconfig: projectConfigs.length > 0, produced }),
                        ...check.publishConfig(entry, projectConfigs.length > 0),
                    ];
                }),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.scoped, Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
