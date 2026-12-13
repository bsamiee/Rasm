import { dirname, join, posix, resolve } from 'node:path';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, joinPathFragments, normalizePath, parseJson, type ProjectGraphProjectNode, type Tree } from '@nx/devkit';
import { NxWorkspace } from '@rasm/nx/workspace';
import { API, type CompilerOptions, ModuleKind, type ParsedCommandLine, ScriptTarget } from '@typescript/native/async';
import { Array, Effect, Equal, Formatter, Function, Match, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface ManifestEntry {
    readonly node: ProjectGraphProjectNode;
    readonly file: string;
    readonly manifest: PackageManifest;
}

interface Options {
    readonly libraries: readonly string[];
    readonly names: Record.ReadonlyRecord<string, string>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TSCONFIG_FILE = /^tsconfig(?:\..+)?\.json$/u;
const TS_DEFAULT_EXCLUDES = ['node_modules', 'bower_components', 'jspm_packages'] as const;
const PASSTHROUGH_EXPORTS = new Set(['./package.json', './tsconfig.base.json', './executors.json', './generators.json', './*.css', './**/*.css']);
const FORBIDDEN_PATH_REF = /(?:^|\/)(?:src|internal)(?:\/|$)|(?:^|\/)index\.ts$/u;
const ARTICLE_OPENER = /^(?:a|an|the)\s/iu;
const TRAILING_PERIOD = /\.\s*$/u;
const TRAILING_GLOBSTAR = /\/\*\*$/u;
const NODE_CODEGEN = /\b(?:node|tsdown)\b/u;
const SOURCE_EXPORT = /^\.\/(?<stem>.+)\.(?<ext>[cm]?ts|tsx)$/u;
const CSS_EXPORT = /^\.\/[^*]+\.css$/u;
const WASM_TYPES_EXPORT = /^\.\/dist\/.+\.d\.mts$/u;
const WASM_DEFAULT_EXPORT = /^\.\/dist\/.+\.mjs$/u;
const ROOT_SOURCE_EXPORT = /^\.\/(?!index\.ts$)[^/*]+\.(?:[cm]?ts|tsx)$/u;
const SUBPATH_EXPORT = /^\.\/[^*]+$/u;
const ALLOWED_DEP_SPECIFIER = /^(?:catalog:|workspace:|link:|file:)/u;
const LEGACY_ENTRY_FIELDS = ['main', 'module', 'types', 'typings'] as const;
const STRICT_SUB_OPTIONS = ['alwaysStrict', 'noImplicitAny', 'noImplicitThis', 'strictBindCallApply', 'strictFunctionTypes', 'strictNullChecks', 'strictPropertyInitialization', 'useUnknownInCatchVariables'] as const;
const DIST_EXT: Record.ReadonlyRecord<string, string> = { ts: 'js', tsx: 'js', mts: 'mjs', cts: 'cjs' };

// --- [MODELS] --------------------------------------------------------------------------

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        description: Schema.optionalKey(Schema.String),
        type: Schema.optionalKey(Schema.String),
        ...Struct.Record(LEGACY_ENTRY_FIELDS, Schema.optionalKey(Schema.String)),
        scripts: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        bin: Schema.optionalKey(Schema.Unknown),
        files: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        sideEffects: Schema.Union([Schema.Boolean, Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
        exports: Schema.optionalKey(Schema.Unknown),
        imports: Schema.optionalKey(Schema.Unknown),
        publishConfig: Schema.Struct({ exports: Schema.optionalKey(Schema.Unknown), imports: Schema.optionalKey(Schema.Unknown) }).pipe(Schema.optionalKey),
        executors: Schema.optionalKey(Schema.String),
        generators: Schema.optionalKey(Schema.String),
        ...NxWorkspace.Dependencies.fields,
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

const decodePackageManifest = Schema.decodeUnknownResult(PackageManifest);
const decodeCompilerOptions = Schema.decodeUnknownOption(CompilerOptionsRecord);
const decodeTsConfigRaw = Schema.decodeResult(TsConfigRaw);

// --- [OPERATIONS] ----------------------------------------------------------------------

const lower = (value: unknown): unknown => (Predicate.isString(value) ? value.toLowerCase() : value);

const TS_DEFAULT_OPTIONS: Record.ReadonlyRecord<string, (value: unknown, effective: CompilerOptions) => boolean> = {
    types: (value) => Array.isArray(value) && value.length === 0,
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

const collectStrings: (value: unknown) => readonly string[] = Match.type<unknown>().pipe(
    Match.when(Predicate.isString, (text) => [text]),
    Match.when(
        (held: unknown): held is readonly unknown[] => Array.isArray(held),
        (items) => items.flatMap((item) => collectStrings(item)),
    ),
    Match.when(Predicate.isReadonlyObject, (record) => Record.values(record).flatMap((item) => collectStrings(item))),
    Match.orElse(Array.empty<string>),
);

const toDistPath = (sourcePath: string): Option.Option<string> =>
    Option.fromNullishOr(SOURCE_EXPORT.exec(sourcePath)?.groups).pipe(
        Option.flatMap(({ stem, ext }) => Option.all({ stem: Option.fromUndefinedOr(stem), mapped: Option.flatMap(Option.fromUndefinedOr(ext), (key) => Record.get(DIST_EXT, key)) })),
        Option.map(({ stem, mapped }) => `./dist/${stem}.${mapped}`),
    );

const isPassthroughExport = (key: string): boolean => PASSTHROUGH_EXPORTS.has(key) || CSS_EXPORT.test(key);

const isConditionalSubpath = (subpath: string, target: unknown): target is Record.ReadonlyRecord<string, string> => {
    const prefix = `${subpath}/`;
    return isPlainRecord(target) && Record.keys(target).length > 0 && Record.values(target).every((entry) => Predicate.isString(entry) && entry.startsWith(prefix) && Option.isSome(toDistPath(entry)) && !entry.slice(prefix.length).includes('/'));
};

const isTypesSubpath = (subpath: string, target: unknown): target is { readonly types: string } => isPlainRecord(target) && Record.keys(target).length === 1 && target['types'] === `${subpath}.d.ts`;

const failing = (rows: readonly (readonly [failed: boolean, message: string])[]): readonly string[] => rows.flatMap(([failed, message]) => (failed ? [message] : []));

const checkDescription = Match.type<string | undefined>().pipe(
    Match.when(
        (text): text is string => Predicate.isString(text) && text.trim().length > 0,
        (text) =>
            failing([
                [TRAILING_PERIOD.test(text), 'description must not end with a period'],
                [ARTICLE_OPENER.test(text.trimStart()), 'description must not open with an article'],
            ]),
    ),
    Match.orElse(() => ['omits package description']),
);

const isValidWasmExport = Match.type<{ readonly key: string; readonly target: unknown }>().pipe(
    Match.when({ key: './package.json' }, ({ target }) => target === './package.json'),
    Match.when({ key: Match.is('./dist/*.json', './dist/*.wasm') }, ({ key, target }) => target === key),
    Match.orElse(({ target }) => isPlainRecord(target) && Record.keys(target).length === 2 && Predicate.isString(target['types']) && WASM_TYPES_EXPORT.test(target['types']) && Predicate.isString(target['default']) && WASM_DEFAULT_EXPORT.test(target['default'])),
);

const isValidSourceExport = Match.type<{ readonly key: string; readonly target: unknown; readonly manifest: PackageManifest; readonly nonManifestExportCount: number }>().pipe(
    Match.when({ key: isPassthroughExport }, ({ key, target }) => target === key),
    Match.when({ key: '.' }, ({ target, nonManifestExportCount }) => target === './plugin.ts' || (nonManifestExportCount === 1 && Predicate.isString(target) && ROOT_SOURCE_EXPORT.test(target))),
    Match.when({ key: './executors/*/executor' }, ({ target, manifest }) => manifest.executors !== undefined && target === './executors/*/executor.ts'),
    Match.when({ key: './generators/*/generator' }, ({ target, manifest }) => manifest.generators !== undefined && target === './generators/*/generator.ts'),
    Match.orElse(({ key, target }) => SUBPATH_EXPORT.test(key) && (Predicate.isString(target) ? SOURCE_EXPORT.exec(target)?.groups?.['stem'] === key.slice(2) : isConditionalSubpath(key, target) || isTypesSubpath(key, target))),
);

const matchesPublishedExport = Match.type<{ readonly key: string; readonly target: unknown; readonly published: unknown }>().pipe(
    Match.when({ key: isPassthroughExport }, ({ target, published }) => published === target),
    Match.when({ target: Predicate.isString }, ({ target, published }) => Option.exists(toDistPath(target), (distPath) => published === distPath)),
    Match.when(
        (input): input is { readonly key: string; readonly target: { readonly types: string }; readonly published: unknown } => isTypesSubpath(input.key, input.target),
        ({ target, published }) => Equal.equals(published, target),
    ),
    Match.when(
        (input): input is { readonly key: string; readonly target: Record.ReadonlyRecord<string, string>; readonly published: unknown } => isConditionalSubpath(input.key, input.target),
        ({ target, published }) => Option.exists(Option.all(Record.map(target, toDistPath)), (distTarget) => Equal.equals(published, distTarget)),
    ),
    Match.orElse(Function.constFalse),
);

const matchesPublishedImport = Match.type<{ readonly target: unknown; readonly published: unknown }>().pipe(
    Match.when({ target: Predicate.isString }, ({ target, published }) => Option.match(toDistPath(target), { onSome: (distPath) => published === distPath, onNone: () => !target.endsWith('.ts') && published === target })),
    Match.when({ target: isPlainRecord }, ({ target, published }) => Equal.equals(target, published)),
    Match.orElse(Function.constFalse),
);

const check = {
    tsconfig: (
        treeRoot: string,
        entry: {
            readonly file: string;
            readonly raw: TsConfigRaw;
            readonly parsed: ParsedCommandLine;
            readonly isSolution: boolean;
            readonly effectiveOptions: Record.ReadonlyRecord<string, unknown>;
            readonly inheritedOptions: Option.Option<Record.ReadonlyRecord<string, unknown>>;
        },
    ): readonly string[] => {
        const { file, raw, parsed, isSolution, effectiveOptions, inheritedOptions } = entry;
        const rawOptions = raw.compilerOptions ?? {};
        const { outDir, declarationDir, noEmit } = parsed.options;
        const configDir = dirname(resolve(treeRoot, file));
        const normalizedOutDir = Option.map(Option.fromUndefinedOr(outDir), (folder) => normalizePath(resolve(treeRoot, folder)));
        return [
            ...Array.fromNullishOr(raw.exclude).flatMap((exclude) => {
                const normalized = exclude.map((pattern) => normalizePath(resolve(configDir, pattern.replaceAll('${configDir}', configDir).replace(TRAILING_GLOBSTAR, ''))));
                const defaults = new Set([...TS_DEFAULT_EXCLUDES.map((folder) => normalizePath(resolve(configDir, folder))), ...Option.toArray(normalizedOutDir), ...Array.fromNullishOr(declarationDir).map((folder) => normalizePath(resolve(treeRoot, folder)))]);
                return [
                    ...failing([
                        [normalized.length > 0 && normalized.every((item) => defaults.has(item)), 'exclude restates TypeScript default excludes, drop it'],
                        [noEmit !== true && !isSolution && Option.exists(normalizedOutDir, (dir) => !normalized.includes(dir)), 'exclude on an emitting config must include outDir'],
                    ]),
                ];
            }),
            ...failing([
                [rawOptions['composite'] === false, 'sets "composite": false, omit it or set "noEmit": true'],
                ['paths' in rawOptions, 'declares compilerOptions.paths, resolve package subpaths through package.json instead'],
                [raw.files === undefined && raw.include?.length === 1 && raw.include[0] === '**/*', 'states redundant include: ["**/*"], drop it'],
                [collectStrings([raw.include, raw.exclude, raw.files, rawOptions['paths'], rawOptions['rootDir']]).some((item) => FORBIDDEN_PATH_REF.test(item)), 'references forbidden src/, internal/, or index.ts path'],
            ]),
            ...Record.toEntries(rawOptions)
                .filter(([key, value]) =>
                    Option.flatMap(inheritedOptions, (inherited) => Option.fromUndefinedOr(inherited[key])).pipe(
                        Option.match({
                            onSome: (base) => Equal.equals(base, effectiveOptions[key]),
                            onNone: () => TS_DEFAULT_OPTIONS[key]?.(value, parsed.options) ?? false,
                        }),
                    ),
                )
                .map(([key]) => `states redundant compilerOptions.${key}, drop it`),
        ];
    },
    manifest: (tree: Tree, { node, manifest }: ManifestEntry, { libraries, names, concreteConfigs }: Options & { readonly concreteConfigs: readonly { readonly parsed: ParsedCommandLine }[] }): readonly string[] => {
        const { root, targets = {} } = node.data;
        const isRoot = root === '.';
        const named = Option.map(Record.get(names, posix.dirname(root)), (prefix) => `${prefix}${posix.basename(root)}`);
        const concreteOmitsNode = concreteConfigs.every(({ parsed }) => !(parsed.options.types ?? []).includes('node'));
        const hasNodeCodegen = [...Record.toEntries(manifest.nx?.targets ?? {}), ...Record.toEntries(targets)]
            .filter(([targetName]) => targetName === 'codegen' || targetName.startsWith('codegen--'))
            .flatMap(([, cfg]) => collectStrings(isPlainRecord(cfg) ? Struct.pick(cfg, ['command', 'options', 'configurations']) : cfg))
            .some((cmd) => NODE_CODEGEN.test(cmd));
        const hasTypesNodeDev = '@types/node' in manifest.devDependencies;
        const hasTypesNodeAny = hasTypesNodeDev || '@types/node' in manifest.dependencies;
        return [
            ...failing([
                [!isRoot && manifest.type !== 'module', 'must set "type": "module"'],
                [!isRoot && manifest.scripts !== undefined && Record.keys(manifest.scripts).length > 0, 'must not declare package.json scripts, infer targets through Nx plugins instead'],
                [!isRoot && tree.exists(joinPathFragments(root, 'project.json')), 'must not carry a sibling project.json alongside package.json'],
                [libraries.some((folder) => NxWorkspace.ancestors(root).includes(folder)) && manifest.sideEffects === undefined, 'must declare sideEffects in a library package manifest'],
            ]),
            ...LEGACY_ENTRY_FIELDS.filter((field) => manifest[field] !== undefined).map((field) => `must omit legacy ${field} field, expose entry points through exports`),
            ...Struct.keys(NxWorkspace.Dependencies.fields).flatMap((field) =>
                Record.toEntries(manifest[field])
                    .filter(([, specifier]) => !ALLOWED_DEP_SPECIFIER.test(specifier))
                    .map(([dep, specifier]) => `${field}.${dep} must use catalog: or workspace: specifier instead of ${Formatter.formatJson(specifier)}`),
            ),
            ...Option.toArray(named)
                .filter((expected) => manifest.name !== undefined && manifest.name !== expected)
                .map((expected) => `must be named ${expected} under ${root}`),
            ...checkDescription(manifest.description),
            ...failing([
                [concreteConfigs.length > 0 && hasTypesNodeDev && concreteOmitsNode && !hasNodeCodegen, "omits 'node' from every concrete tsconfig and runs no node/tsdown codegen, drop @types/node from devDependencies"],
                [concreteConfigs.length > 0 && !hasTypesNodeAny && !concreteOmitsNode, "uses 'node' in tsconfig compilerOptions.types without @types/node in devDependencies"],
                [collectStrings([manifest.exports, manifest.imports, manifest.publishConfig, manifest.bin, manifest.files, manifest.sideEffects]).some((item) => FORBIDDEN_PATH_REF.test(item)), 'references forbidden src/, internal/, or index.ts path'],
            ]),
        ];
    },
    exports: (tree: Tree, { node, manifest }: ManifestEntry, { hasTsconfig, produced }: { readonly hasTsconfig: boolean; readonly produced: readonly string[] }): readonly string[] => {
        const { root } = node.data;
        const exportsRecord = isPlainRecord(manifest.exports) ? manifest.exports : undefined;
        const isPrebuiltWasm = !hasTsconfig && exportsRecord !== undefined && Record.toEntries(exportsRecord).some(([key, target]) => key === './dist/*.wasm' || key === './dist/*.json' || (isPlainRecord(target) && Predicate.isString(target['default']) && target['default'].endsWith('.mjs')));
        const exportKeys = exportsRecord === undefined ? [] : Record.keys(exportsRecord);
        const nonManifestExportCount = exportKeys.filter((key) => key !== './package.json').length;
        const codeExportKeys = exportKeys.filter((key) => !isPassthroughExport(key));
        return [
            ...collectStrings(manifest.exports)
                .filter((target) => !target.includes('*'))
                .map((target) => joinPathFragments(root, target))
                .filter((target) => !tree.exists(target) && !produced.some((output) => NxWorkspace.isContained(posix.relative(output, target))))
                .map((target) => `exports names missing file ${target}`),
            ...failing([
                [manifest.exports !== undefined && exportsRecord?.['./package.json'] !== './package.json', 'exports must expose "./package.json": "./package.json"'],
                [Array.window(codeExportKeys, 2).some(([prev, next]) => prev > next), 'exports keys must be sorted alphabetically'],
                [exportKeys.includes('./package.json') && exportKeys.at(-1) !== './package.json', 'exports must place "./package.json" last'],
            ]),
            ...(exportsRecord === undefined
                ? []
                : Record.toEntries(exportsRecord).flatMap(([key, target]) => {
                      const valid = isPrebuiltWasm ? isValidWasmExport({ key, target }) : isValidSourceExport({ key, target, manifest, nonManifestExportCount });
                      return valid ? [] : [`export ${Formatter.formatJson(key)} violates closed 1:1 exports`];
                  })),
        ];
    },
    publishConfig: ({ manifest }: ManifestEntry, hasTsconfig: boolean): readonly string[] => {
        const exportsRecord = isPlainRecord(manifest.exports) ? manifest.exports : undefined;
        const pubExportsRecord = isPlainRecord(manifest.publishConfig?.exports) ? manifest.publishConfig.exports : undefined;
        const importsRecord = isPlainRecord(manifest.imports) ? manifest.imports : undefined;
        const pubImportsRecord = isPlainRecord(manifest.publishConfig?.imports) ? manifest.publishConfig.imports : undefined;
        const parityChecks = [
            { field: 'exports', stated: exportsRecord, published: pubExportsRecord, matches: (key: string, target: unknown, published: unknown) => matchesPublishedExport({ key, target, published }) },
            { field: 'imports', stated: importsRecord, published: pubImportsRecord, matches: (_key: string, target: unknown, published: unknown) => matchesPublishedImport({ target, published }) },
        ] as const;
        return [
            ...failing([
                [manifest.publishConfig?.exports !== undefined && pubExportsRecord?.['./package.json'] !== './package.json', 'publishConfig.exports must expose "./package.json": "./package.json"'],
                [manifest.publishConfig !== undefined && hasTsconfig && exportsRecord !== undefined && pubExportsRecord === undefined, 'publishConfig must define exports matching manifest exports'],
                [pubExportsRecord !== undefined && importsRecord !== undefined && pubImportsRecord === undefined, 'publishConfig must define imports matching manifest imports'],
            ]),
            ...parityChecks.flatMap(({ field, stated, published, matches }) =>
                stated === undefined || published === undefined
                    ? []
                    : [
                          ...new Set(Record.keys(stated))
                              .symmetricDifference(new Set(Record.keys(published)))
                              .values()
                              .map((subpath) => `${field} and publishConfig.${field} disagree on subpath ${Formatter.formatJson(subpath)}`),
                          ...Record.toEntries(stated)
                              .filter(([key, target]) => published[key] !== undefined && !matches(key, target, published[key]))
                              .map(([key]) => `publishConfig.${field}[${Formatter.formatJson(key)}] does not match ${field}`),
                      ],
            ),
        ];
    },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule<Options>({
    name: 'typescript',
    category: 'consistency',
    description: 'Validates tsconfig hygiene, outDir and exclude invariants, package manifest rules, @types/node parity, and closed 1:1 exports with publishConfig parity.',
    implementation: ({ tree, projectGraph, ruleOptions }) =>
        Effect.gen(function* () {
            const api = yield* Effect.acquireDisposable(Effect.sync(() => new API({ cwd: tree.root })));
            const nodes = Record.values(projectGraph.nodes);
            const tsconfigEntries = nodes.flatMap(({ name, data: { root } }) =>
                tree
                    .children(root)
                    .filter((entry) => TSCONFIG_FILE.test(entry))
                    .map((entry) => {
                        const file = joinPathFragments(root, entry);
                        return { name, root, entry, file, fullPath: join(tree.root, file) };
                    }),
            );
            const [configs, configFailures] = yield* Effect.partition(
                tsconfigEntries,
                ({ name, root, entry, file, fullPath }) =>
                    Effect.gen(function* () {
                        const parsed = yield* Effect.tryPromise({ try: () => api.parseConfigFile(fullPath), catch: (cause) => (Error.isError(cause) ? cause.message : Formatter.format(cause)) });
                        const raw = yield* UndefinedOr.match(
                            parsed.errors.find((diag) => diag.code !== 18_003),
                            { onDefined: (diag) => Effect.fail(diag.text), onUndefined: () => Effect.fromResult(decodeTsConfigRaw(parsed.raw ?? {}).pipe(Result.mapError((cause) => cause.message))) },
                        );
                        const effectiveOptions = decodeCompilerOptions(parsed.options).pipe(Option.getOrElse(() => ({})));
                        const inheritedOptions = yield* raw.extends !== undefined && Record.keys(raw.compilerOptions ?? {}).length > 0
                            ? Effect.tryPromise({
                                  try: () => api.parseJsonConfigFileContent({ extends: raw.extends }, { configDirectory: dirname(fullPath) }),
                                  catch: Function.constVoid,
                              }).pipe(
                                  Effect.map((base) => decodeCompilerOptions(base.options)),
                                  Effect.orElseSucceed(Option.none<Record.ReadonlyRecord<string, unknown>>),
                              )
                            : Effect.succeedNone;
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
                                Result.flatMap((parsed) => decodePackageManifest(parsed).pipe(Result.mapError((cause) => cause.message))),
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
                ...configs.flatMap((entry) => check.tsconfig(tree.root, entry).map((message) => ({ sourceProject: entry.name, file: entry.file, message }))),
                ...Array.dedupe(
                    configs.flatMap(({ name, root, parsed: { options } }) =>
                        Array.fromNullishOr(options.outDir)
                            .map((folder) => NxWorkspace.relativize(tree.root, folder))
                            .filter((outDir) => outDir !== NxWorkspace.normalizeRoot(root))
                            .map((outDir) => ({ sourceProject: name, file: joinPathFragments(outDir, 'package.json') })),
                    ),
                )
                    .filter(({ file }) => tree.exists(file))
                    .map((found) => ({ ...found, message: 'sits in an outDir, where it breaks Node ESM package resolution' })),
                ...manifests.flatMap((entry) => {
                    const projectConfigs = configsByProject[entry.node.name] ?? [];
                    const produced = [
                        ...projectConfigs.flatMap(({ parsed: { options } }) => Array.fromNullishOr(options.outDir).map((folder) => NxWorkspace.relativize(tree.root, folder))),
                        ...Record.keys(entry.node.data.targets ?? {}).flatMap((target) => getOutputsForTargetAndConfiguration({ project: entry.node.name, target }, {}, entry.node)),
                    ];
                    return [...check.manifest(tree, entry, { ...ruleOptions, concreteConfigs: projectConfigs.filter(({ isConcrete }) => isConcrete) }), ...check.exports(tree, entry, { hasTsconfig: projectConfigs.length > 0, produced }), ...check.publishConfig(entry, projectConfigs.length > 0)].map((message) => ({
                        sourceProject: entry.node.name,
                        file: entry.file,
                        message,
                    }));
                }),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.scoped, Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
