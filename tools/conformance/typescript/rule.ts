import { existsSync, readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join, posix, relative, resolve } from 'node:path';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, joinPathFragments, normalizePath, parseJson, type ProjectGraphProjectNode, type Tree } from '@nx/devkit';
import { NxWorkspace } from '@rasm/nx/workspace';
import { API, ModuleKind, type ParsedCommandLine, ScriptTarget } from '@typescript/native/async';
import { serverFS } from '@typescript/native/fs';
import tsconfigSchema from '@typescript/native/schemas/tsconfig.schema.json' with { type: 'json' };
import { Array, Effect, Equal, Formatter, Function, Match, Option, Order, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { Yaml } from 'effect/encoding';
import { matchOutputPaths } from 'nx/src/native';

// --- [TYPES] ---------------------------------------------------------------------------

interface ManifestEntry {
    readonly node: ProjectGraphProjectNode;
    readonly file: string;
    readonly manifest: PackageManifest;
}

interface Options {
    readonly libraries: readonly string[];
    readonly names: Record.ReadonlyRecord<string, string>;
    readonly alignedGroups?: Record.ReadonlyRecord<string, readonly string[]>;
}

interface Catalogs {
    readonly defaultCatalog: Record.ReadonlyRecord<string, string>;
    readonly namedCatalogs: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, string>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TSCONFIG_FILE = /^tsconfig(?:\..+)?\.json$/u;
const TS_DEFAULT_EXCLUDES = ['node_modules', 'bower_components', 'jspm_packages'] as const;
const PASSTHROUGH_EXPORTS = new Set(['./package.json', './tsconfig.base.json', './executors.json', './generators.json', './*.css', './**/*.css']);
const TRAILING_GLOBSTAR = /\/\*\*$/u;
const NODE_CODEGEN = /\b(?:node|tsdown)\b/u;
const SOURCE_EXPORT = /^\.\/(?<stem>.+)\.(?:[cm]?ts|tsx)$/u;
const PACKED_SOURCE = /^\.\/(?<path>.+)(?<!\.d)\.(?:(?<module>[cm])ts|tsx?)$/u;
const CSS_EXPORT = /^\.\/[^*]+\.css$/u;
const WASM_TYPES_EXPORT = /^\.\/dist\/.+\.d\.mts$/u;
const WASM_DEFAULT_EXPORT = /^\.\/dist\/.+\.mjs$/u;
const ROOT_SOURCE_EXPORT = /^\.\/(?!index\.ts$)[^/*]+\.(?:[cm]?ts|tsx)$/u;
const SUBPATH_EXPORT = /^\.\/[^*]+$/u;
const ALLOWED_DEP_SPECIFIER = /^(?:catalog:|workspace:|link:|file:)/u;
const LEGACY_ENTRY_FIELDS = ['main', 'module', 'types', 'typings'] as const;
const STRICT_SUBFLAGS = new Set(['noImplicitAny', 'noImplicitThis', 'strictBindCallApply', 'strictFunctionTypes', 'strictNullChecks', 'strictPropertyInitialization', 'useUnknownInCatchVariables']);
const PATH_OPTIONS = new Set(['outDir', 'declarationDir', 'rootDir', 'tsBuildInfoFile']);
const SCHEMA_DEFAULTS = new Map<string, unknown>(Record.toEntries<string, unknown>(tsconfigSchema.definitions.compilerOptions.properties).flatMap(([key, prop]) => (Predicate.isReadonlyObject(prop) && 'default' in prop ? [[key, prop['default']] as const] : [])));

// --- [MODELS] --------------------------------------------------------------------------

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        version: Schema.optionalKey(Schema.String),
        private: Schema.optionalKey(Schema.Boolean),
        description: Schema.optionalKey(Schema.String),
        type: Schema.optionalKey(Schema.String),
        ...Struct.Record(LEGACY_ENTRY_FIELDS, Schema.optionalKey(Schema.String)),
        scripts: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        bin: Schema.optionalKey(Schema.Unknown),
        files: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        sideEffects: Schema.Union([Schema.Boolean, Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
        os: Schema.optionalKey(Schema.Unknown),
        exports: Schema.optionalKey(Schema.Unknown),
        imports: Schema.optionalKey(Schema.Unknown),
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

const PnpmWorkspaceSchema = Schema.Struct({
    catalog: Schema.Record(Schema.String, Schema.String).pipe(Schema.optionalKey),
    catalogs: Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.String)).pipe(Schema.optionalKey),
});

const FixAction = Schema.TaggedUnion({
    DropTsconfigPath: { file: Schema.NonEmptyString, path: Schema.NonEmptyArray(Schema.NonEmptyString) },
    NormalizeExports: { file: Schema.NonEmptyString },
});

const decodePackageManifest = Schema.decodeUnknownResult(PackageManifest);
const decodeCompilerOptions = Schema.decodeUnknownOption(CompilerOptionsRecord);
const decodeTsConfigRaw = Schema.decodeUnknownResult(TsConfigRaw);
const decodePnpmWorkspace = Schema.decodeUnknownOption(PnpmWorkspaceSchema);
const decodeFixAction = Schema.decodeUnknownOption(FixAction);

// --- [OPERATIONS] ----------------------------------------------------------------------

const lower = (value: unknown): unknown => (Predicate.isString(value) ? value.toLowerCase() : value);

const dropTsconfig = (file: string, path: readonly [string, ...string[]]): typeof FixAction.Type => FixAction.cases.DropTsconfigPath.make({ file, path });

const normalizeExports = (file: string): typeof FixAction.Type => FixAction.cases.NormalizeExports.make({ file });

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

const isPassthroughExport = (key: string): boolean => PASSTHROUGH_EXPORTS.has(key) || CSS_EXPORT.test(key);

const failing = (rows: readonly (readonly [failed: boolean, message: string, fix?: typeof FixAction.Type | undefined])[]): readonly { readonly message: string; readonly fix?: typeof FixAction.Type }[] => rows.flatMap(([failed, message, fix]) => (failed ? [{ message, ...(fix !== undefined && { fix }) }] : []));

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
    Match.orElse(({ key, target }) => {
        const prefix = `${key}/`;
        return (
            SUBPATH_EXPORT.test(key) &&
            (Predicate.isString(target)
                ? SOURCE_EXPORT.exec(target)?.groups?.['stem'] === key.slice(2)
                : isPlainRecord(target) &&
                  ((Record.keys(target).length === 1 && target['types'] === `${key}.d.ts`) || (Record.values(target).length > 0 && Record.values(target).every((entry) => Predicate.isString(entry) && entry.startsWith(prefix) && SOURCE_EXPORT.test(entry) && !entry.slice(prefix.length).includes('/')))))
        );
    }),
);

const matchesFilePattern = (rel: string, rawPattern: string): boolean => {
    const pattern = rawPattern.replace(/^\.\//u, '').replace(/\/$/u, '');
    return rel === pattern || rel.startsWith(`${pattern}/`) || posix.matchesGlob(rel, pattern) || (pattern.includes('**/*') && posix.matchesGlob(rel, pattern.replace('**/*', '*')));
};

const check = {
    tsconfig: (
        treeRoot: string,
        entry: {
            readonly root: string;
            readonly file: string;
            readonly raw: TsConfigRaw;
            readonly parsed: ParsedCommandLine;
            readonly isSolution: boolean;
            readonly isConcrete: boolean;
            readonly extendsRootBase: boolean;
            readonly selectedByDefault: boolean;
            readonly effectiveOptions: Record.ReadonlyRecord<string, unknown>;
            readonly inheritedOptions: Option.Option<Record.ReadonlyRecord<string, unknown>>;
            readonly inheritedRaw: Map<string, TsConfigRaw>;
        },
        hasRootBase: boolean,
    ): readonly { readonly message: string; readonly fix?: typeof FixAction.Type }[] => {
        const { root, file, raw, parsed, isSolution, isConcrete, extendsRootBase, selectedByDefault, effectiveOptions, inheritedOptions, inheritedRaw } = entry;
        const rawOptions = raw.compilerOptions ?? {};
        const { outDir, declarationDir, noEmit } = parsed.options;
        const configDir = dirname(resolve(treeRoot, file));
        const normalizedOutDir = Option.map(Option.fromUndefinedOr(outDir), (folder) => normalizePath(resolve(treeRoot, folder)));
        return [
            ...Array.fromNullishOr(raw.exclude).flatMap((exclude) => {
                const normalized = exclude.map((pattern) => normalizePath(resolve(configDir, pattern.replaceAll('${configDir}', configDir).replace(TRAILING_GLOBSTAR, ''))));
                const defaults = new Set([...TS_DEFAULT_EXCLUDES.map((folder) => normalizePath(resolve(configDir, folder))), ...Option.toArray(normalizedOutDir), ...Array.fromNullishOr(declarationDir).map((folder) => normalizePath(resolve(treeRoot, folder)))]);
                return failing([
                    [normalized.length > 0 && normalized.every((item) => defaults.has(item)), 'exclude restates TypeScript default excludes, drop it', dropTsconfig(file, ['exclude'])],
                    [noEmit !== true && !isSolution && Option.exists(normalizedOutDir, (dir) => !normalized.includes(dir)), 'exclude on an emitting config must include outDir'],
                ]);
            }),
            ...failing([
                [rawOptions['composite'] === false, 'sets "composite": false, omit it or set "noEmit": true'],
                [rawOptions['incremental'] === false, 'sets "incremental": false, omit it so TypeScript keeps incremental build info'],
                [hasRootBase && isConcrete && !extendsRootBase, 'concrete tsconfig must extend tsconfig.base.json directly or transitively'],
                ['paths' in rawOptions, 'declares compilerOptions.paths, resolve package subpaths through package.json instead'],
                [selectedByDefault, 'states an include its base or the TypeScript default already selects, drop it', dropTsconfig(file, ['include'])],
                [isSolution && root !== '.' && raw.extends !== undefined, 'solution config extends a base it never compiles, drop extends', dropTsconfig(file, ['extends'])],
            ]),
            ...Record.toEntries(rawOptions)
                .filter(([key, value]) =>
                    (PATH_OPTIONS.has(key)
                        ? Array.findFirst(
                              [...inheritedRaw.entries()].flatMap(([parentPath, cfg]) => {
                                  const rawPath = cfg.compilerOptions?.[key];
                                  return Predicate.isString(rawPath) ? [normalizePath(resolve(dirname(parentPath), rawPath.replaceAll('${configDir}', configDir)))] : [];
                              }),
                              Function.constTrue,
                          )
                        : Option.flatMap(inheritedOptions, (inherited) => Option.fromUndefinedOr(inherited[key]))
                    ).pipe(
                        Option.match({
                            onSome: (base) => Equal.equals(base, PATH_OPTIONS.has(key) && Predicate.isString(effectiveOptions[key]) ? normalizePath(resolve(treeRoot, effectiveOptions[key])) : effectiveOptions[key]),
                            onNone: () =>
                                Match.value(key).pipe(
                                    Match.when(Match.is('composite', 'incremental'), () => value === true && key === 'incremental' && parsed.options.composite === true),
                                    Match.when('types', () => Array.isArray(value) && value.length === 0),
                                    Match.when('allowJs', () => value === false && parsed.options.checkJs !== true),
                                    Match.when(
                                        (name) => STRICT_SUBFLAGS.has(name),
                                        () => value === true && parsed.options.strict !== false,
                                    ),
                                    Match.when('isolatedModules', () => (parsed.options.verbatimModuleSyntax === true ? value === true : value === false)),
                                    Match.when('declaration', () => parsed.options.composite === true && value === true),
                                    Match.when('moduleResolution', () => (lower(value) === 'nodenext' && parsed.options.module === ModuleKind.NodeNext) || (lower(value) === 'bundler' && parsed.options.module === ModuleKind.Preserve)),
                                    Match.when('moduleDetection', () => lower(value) === 'auto' || (lower(value) === 'force' && (parsed.options.module === ModuleKind.NodeNext || parsed.options.module === ModuleKind.Preserve))),
                                    Match.when('resolveJsonModule', () => (parsed.options.module === ModuleKind.NodeNext || parsed.options.module === ModuleKind.Preserve ? value === true : value === false)),
                                    Match.when('useDefineForClassFields', () => value === true && (parsed.options.target ?? ScriptTarget.ESNext) >= ScriptTarget.ES2022),
                                    Match.when('rootDir', () => parsed.options.rootDir !== undefined && parsed.options.configFilePath !== undefined && normalizePath(parsed.options.rootDir) === normalizePath(dirname(parsed.options.configFilePath))),
                                    Match.orElse(() => SCHEMA_DEFAULTS.has(key) && Equal.equals(lower(value), lower(SCHEMA_DEFAULTS.get(key)))),
                                ),
                        }),
                    ),
                )
                .map(([key]) => ({ message: `states redundant compilerOptions.${key}, drop it`, fix: dropTsconfig(file, ['compilerOptions', key]) })),
        ];
    },
    manifest: (tree: Tree, { node, manifest }: ManifestEntry, { libraries, names, concreteConfigs, catalogs }: Options & { readonly concreteConfigs: readonly { readonly parsed: ParsedCommandLine }[]; readonly catalogs: Option.Option<Catalogs> }): readonly { readonly message: string }[] => {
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
                [manifest.os !== undefined, 'must omit package.json os field, derive platform constraints structurally from inputs instead'],
                [!isRoot && manifest.scripts !== undefined && Record.keys(manifest.scripts).length > 0, 'must not declare package.json scripts, infer targets through Nx plugins instead'],
                [!isRoot && tree.exists(joinPathFragments(root, 'project.json')), 'must not carry a sibling project.json alongside package.json'],
                [libraries.some((folder) => NxWorkspace.ancestors(root).includes(folder)) && manifest.sideEffects === undefined, 'must declare sideEffects in a library package manifest'],
                [manifest.description === undefined || manifest.description.trim().length === 0, 'omits package description'],
            ]),
            ...LEGACY_ENTRY_FIELDS.flatMap((field) => (manifest[field] === undefined ? [] : [{ message: `must omit legacy ${field} field, expose entry points through exports` }])),
            ...Struct.keys(NxWorkspace.Dependencies.fields).flatMap((field) =>
                Record.toEntries(manifest[field]).flatMap(([dep, specifier]) =>
                    Match.value(specifier).pipe(
                        Match.when(
                            (spec) => !ALLOWED_DEP_SPECIFIER.test(spec),
                            (spec) => [{ message: `${field}.${dep} must use catalog: or workspace: specifier instead of ${Formatter.formatJson(spec)}` }],
                        ),
                        Match.when(
                            (spec) => spec.startsWith('catalog:'),
                            (spec) => {
                                const catalogName = spec.slice('catalog:'.length);
                                return Option.match(catalogs, {
                                    onNone: Array.empty,
                                    onSome: ({ defaultCatalog, namedCatalogs }) => {
                                        const table = catalogName === '' ? defaultCatalog : namedCatalogs[catalogName];
                                        return table !== undefined && Record.has(table, dep) ? [] : [{ message: `${field}.${dep} references missing ${spec} entry in pnpm-workspace.yaml` }];
                                    },
                                });
                            },
                        ),
                        Match.orElse(Array.empty<{ readonly message: string }>),
                    ),
                ),
            ),
            ...Option.toArray(named)
                .filter((expected) => manifest.name !== undefined && manifest.name !== expected)
                .map((expected) => ({ message: `must be named ${expected} under ${root}` })),
            ...failing([
                [concreteConfigs.length > 0 && hasTypesNodeDev && concreteOmitsNode && !hasNodeCodegen, "omits 'node' from every concrete tsconfig and runs no node/tsdown codegen, drop @types/node from devDependencies"],
                [concreteConfigs.length > 0 && !hasTypesNodeAny && !concreteOmitsNode, "uses 'node' in tsconfig compilerOptions.types without @types/node in devDependencies"],
            ]),
        ];
    },
    exports: (tree: Tree, { node, file, manifest }: ManifestEntry, { hasTsconfig, produced }: { readonly hasTsconfig: boolean; readonly produced: readonly string[][] }): readonly { readonly message: string; readonly fix?: typeof FixAction.Type }[] => {
        const { root } = node.data;
        const isRoot = root === '.';
        const isPublishable = !isRoot && manifest.version !== undefined && manifest.private !== true;
        const exportsRecord = isPlainRecord(manifest.exports) ? manifest.exports : undefined;
        const isPrebuiltWasm = !hasTsconfig && exportsRecord !== undefined && Record.toEntries(exportsRecord).some(([key, target]) => key === './dist/*.wasm' || key === './dist/*.json' || (isPlainRecord(target) && Predicate.isString(target['default']) && target['default'].endsWith('.mjs')));
        const exportKeys = exportsRecord === undefined ? [] : Record.keys(exportsRecord);
        const nonManifestExportCount = exportKeys.filter((key) => key !== './package.json').length;
        const codeExportKeys = exportKeys.filter((key) => !isPassthroughExport(key));
        const exportTargets = Array.dedupe(collectStrings(manifest.exports));
        const filesViolations =
            isPublishable && manifest.exports !== undefined
                ? UndefinedOr.match(manifest.files, {
                      onUndefined: () => [{ message: 'publishable package must declare files covering exports' }],
                      onDefined: (files) => {
                          const [positives, negations] = Array.partition(files, (entry) => (entry.startsWith('!') ? Result.fail(entry.slice(1)) : Result.succeed(entry)));
                          return exportTargets
                              .filter((target) => {
                                  const probe = target.replace(PACKED_SOURCE, './dist/$<path>.$<module>js').replace(/^\.\//u, '').replaceAll('*', 'x');
                                  return target !== './package.json' && (!positives.some((pattern) => matchesFilePattern(probe, pattern)) || negations.some((pattern) => matchesFilePattern(probe, pattern)));
                              })
                              .map((target) => ({ message: `publishable package files omits export target ${target}` }));
                      },
                  })
                : [];
        return [
            ...exportTargets
                .filter((target) => !target.includes('*'))
                .map((target) => joinPathFragments(root, target))
                .filter((target) => !tree.isFile(target) && (tree.exists(target) || !produced.some((outputs) => matchOutputPaths(outputs, [target])[0] === true)))
                .map((target) => ({ message: `exports names missing file ${target}` })),
            ...filesViolations,
            ...failing([
                [manifest.exports !== undefined && exportsRecord?.['./package.json'] !== './package.json', 'exports must expose "./package.json": "./package.json"', exportsRecord === undefined ? undefined : normalizeExports(file)],
                [Array.window(codeExportKeys, 2).some(([prev, next]) => prev > next), 'exports keys must be sorted alphabetically', normalizeExports(file)],
                [exportKeys.includes('./package.json') && exportKeys.at(-1) !== './package.json', 'exports must place "./package.json" last', normalizeExports(file)],
            ]),
            ...(exportsRecord === undefined
                ? []
                : Record.toEntries(exportsRecord).flatMap(([key, target]) => {
                      const valid = isPrebuiltWasm ? isValidWasmExport({ key, target }) : isValidSourceExport({ key, target, manifest, nonManifestExportCount });
                      return valid ? [] : [{ message: `export ${Formatter.formatJson(key)} violates closed 1:1 exports` }];
                  })),
        ];
    },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule<Options>({
    name: 'typescript',
    category: 'consistency',
    description: 'Validates tsconfig hygiene, base inheritance, incremental build settings, outDir and exclude invariants, package manifest rules, pnpm catalog integrity and aligned groups, publishable files coverage, @types/node parity, and closed 1:1 exports.',
    implementation: ({ tree, projectGraph, ruleOptions }) =>
        Effect.gen(function* () {
            const rootBase = tree.isFile('tsconfig.base.json') ? normalizePath(resolve(tree.root, 'tsconfig.base.json')) : undefined;
            const nodes = Record.values(projectGraph.nodes);
            const tsconfigEntries = nodes.flatMap(({ name, data: { root } }) =>
                tree
                    .children(root)
                    .filter((entry) => TSCONFIG_FILE.test(entry) && tree.isFile(joinPathFragments(root, entry)))
                    .map((entry) => {
                        const file = joinPathFragments(root, entry);
                        return { name, root, entry, file, fullPath: join(tree.root, file) };
                    }),
            );
            const [configs, configFailures] = yield* Array.match(tsconfigEntries, {
                onEmpty: () => Effect.succeed([Array.empty<never>(), Array.empty<ConformanceViolation>()] as const),
                onNonEmpty: Effect.fnUntraced(function* (entries) {
                    const workspaceRel = (abs: string) => Option.liftPredicate(normalizePath(relative(tree.root, abs)), NxWorkspace.isWorkspacePath);
                    const api = yield* Effect.acquireDisposable(
                        Effect.sync(
                            () =>
                                new API({
                                    cwd: tree.root,
                                    fs: {
                                        directoryExists: (abs) =>
                                            Option.match(workspaceRel(abs), {
                                                onNone: () => serverFS.useOS,
                                                onSome: (rel) => rel === '' || (tree.exists(rel) && !tree.isFile(rel)),
                                            }),
                                        fileExists: (abs) =>
                                            Option.match(workspaceRel(abs), {
                                                onNone: () => serverFS.useOS,
                                                onSome: (rel) => rel !== '' && tree.isFile(rel),
                                            }),
                                        readFile: (abs) =>
                                            Option.match(workspaceRel(abs), {
                                                onNone: () => serverFS.useOS,
                                                onSome: (rel) => (rel !== '' && tree.isFile(rel) ? (tree.read(rel, 'utf-8') ?? undefined) : undefined),
                                            }),
                                        getAccessibleEntries: (abs) =>
                                            Option.match(workspaceRel(abs), {
                                                onNone: () => serverFS.useOS,
                                                onSome: (rel) => {
                                                    const [files, directories] = Array.partition(tree.children(rel), (name) => {
                                                        const child = rel === '' ? name : joinPathFragments(rel, name);
                                                        return tree.isFile(child) ? Result.succeed(name) : Result.fail(name);
                                                    });
                                                    return { files: [...files], directories: [...directories], symlinks: undefined };
                                                },
                                            }),
                                        realpath: (abs) => (Option.isSome(workspaceRel(abs)) ? serverFS.identity : serverFS.useOS),
                                        stat: (abs) => (Option.isSome(workspaceRel(abs)) ? serverFS.fakeStat : serverFS.useOS),
                                        writeFile: serverFS.noop,
                                        removeFile: serverFS.noop,
                                    },
                                }),
                        ),
                    );
                    const rawCache = new Map<string, Option.Option<TsConfigRaw>>();
                    const resolveParent = (fromAbs: string, spec: string): Option.Option<string> =>
                        spec.startsWith('.') || spec.startsWith('/')
                            ? Array.findFirst([resolve(dirname(fromAbs), spec), `${resolve(dirname(fromAbs), spec)}.json`, join(resolve(dirname(fromAbs), spec), 'tsconfig.json')], (candidate) =>
                                  Option.match(workspaceRel(candidate), {
                                      onSome: (rel) => tree.isFile(rel),
                                      onNone: () => existsSync(candidate),
                                  }),
                              )
                            : Result.getSuccess(Result.try(() => createRequire(fromAbs).resolve(spec)));
                    const collectAncestors = (abs: string, seen: ReadonlySet<string>): readonly (readonly [string, TsConfigRaw])[] => {
                        const normalized = normalizePath(abs);
                        return seen.has(normalized)
                            ? []
                            : Option.match(
                                  rawCache.getOrInsertComputed(abs, () =>
                                      workspaceRel(abs).pipe(
                                          Option.match({
                                              onSome: (rel) => Option.fromNullishOr(tree.isFile(rel) ? tree.read(rel, 'utf-8') : null),
                                              onNone: () => Option.fromNullishOr(existsSync(abs) ? readFileSync(abs, 'utf-8') : null),
                                          }),
                                          Option.flatMap((content) => Result.getSuccess(Result.try((): unknown => parseJson(content)).pipe(Result.flatMap(decodeTsConfigRaw)))),
                                      ),
                                  ),
                                  {
                                      onNone: Array.empty,
                                      onSome: (raw) => {
                                          const nextSeen = new Set([...seen, normalized]);
                                          const parents = Array.ensure(raw.extends ?? [])
                                              .toReversed()
                                              .flatMap((spec) => Option.toArray(resolveParent(abs, spec)));
                                          return [[abs, raw] as const, ...parents.flatMap((parent) => collectAncestors(parent, nextSeen))];
                                      },
                                  },
                              );
                    };
                    const [parsedConfigs, failures] = yield* Effect.partition(
                        entries,
                        ({ name, root, entry, file, fullPath }) =>
                            Effect.gen(function* () {
                                const parsed = yield* Effect.tryPromise({ try: () => api.parseConfigFile(fullPath), catch: (cause) => (Error.isError(cause) ? cause.message : Formatter.format(cause)) });
                                const raw = yield* UndefinedOr.match(
                                    parsed.errors.find((diag) => diag.code !== 18_003),
                                    {
                                        onDefined: (diag) => Effect.fail(diag.text),
                                        onUndefined: () =>
                                            Effect.try({ try: (): unknown => parseJson(tree.read(file, 'utf-8') ?? ''), catch: (cause) => (Error.isError(cause) ? cause.message : Formatter.format(cause)) }).pipe(
                                                Effect.flatMap((stated) => Effect.fromResult(decodeTsConfigRaw(stated).pipe(Result.mapError((cause) => cause.message)))),
                                            ),
                                    },
                                );
                                const effectiveOptions = decodeCompilerOptions(parsed.options).pipe(Option.getOrElse(() => ({})));
                                const chain = collectAncestors(fullPath, new Set());
                                const visited = new Set(chain.map(([abs]) => normalizePath(abs)));
                                const inherited = new Map(chain.slice(1));
                                const directParents = Array.ensure(raw.extends ?? []).flatMap((spec) => Option.toArray(resolveParent(fullPath, spec)));
                                const selectedByDefault = Option.exists(Option.fromUndefinedOr(raw.include), (include) => {
                                    const selected = inherited.entries().find(([, config]) => config.include !== undefined);
                                    const absolutePatterns = (path: string, patterns: readonly string[]) => new Set(patterns.map((pattern) => resolve(dirname(path), pattern)));
                                    const previous = selected?.[1].include ?? (raw.files === undefined && inherited.values().every((config) => config.files === undefined) ? ['**/*'] : []);
                                    return absolutePatterns(fullPath, include).symmetricDifference(absolutePatterns(selected?.[0] ?? fullPath, previous)).size === 0;
                                });
                                const isSolution = raw.files?.length === 0 && (raw.include === undefined || raw.include.length === 0);
                                const isConcrete = entry !== 'tsconfig.base.json' && !isSolution;
                                const extendsRootBase = rootBase !== undefined && visited.has(rootBase);
                                return { name, root, file, fullPath, parsed, raw, effectiveOptions, inherited, directParents, isSolution, selectedByDefault, isConcrete, extendsRootBase };
                            }).pipe(Effect.mapError((reason) => ({ sourceProject: name, file, message: `does not parse as a tsconfig, ${reason}` }))),
                        { concurrency: 'unbounded' },
                    );
                    const parsedByFullPath = new Map(parsedConfigs.map((cfg) => [normalizePath(cfg.fullPath), cfg.effectiveOptions] as const));
                    const uniqueParentKeys = Array.dedupe(
                        parsedConfigs
                            .filter(({ raw, directParents }) => raw.extends !== undefined && Record.keys(raw.compilerOptions ?? {}).length > 0 && directParents.length > 0)
                            .map(({ directParents }) => directParents.map(normalizePath).join('\0'))
                            .filter((key) => !parsedByFullPath.has(key)),
                    );
                    const cachedParentOptions = new Map<string, Option.Option<Record.ReadonlyRecord<string, unknown>>>(
                        yield* Effect.forEach(
                            uniqueParentKeys,
                            (key) =>
                                Effect.tryPromise({
                                    try: () => api.parseJsonConfigFileContent({ extends: key.split('\0') }, { configDirectory: tree.root }),
                                    catch: Function.constVoid,
                                }).pipe(
                                    Effect.map((base) => [key, decodeCompilerOptions(base.options)] as const),
                                    Effect.orElseSucceed(() => [key, Option.none<Record.ReadonlyRecord<string, unknown>>()] as const),
                                ),
                            { concurrency: 'unbounded' },
                        ),
                    );
                    const resolvedConfigs = parsedConfigs.map((cfg) => {
                        const parentKey = cfg.directParents.map(normalizePath).join('\0');
                        const inheritedOptions =
                            cfg.raw.extends !== undefined && Record.keys(cfg.raw.compilerOptions ?? {}).length > 0 && cfg.directParents.length > 0
                                ? Option.fromUndefinedOr(parsedByFullPath.get(parentKey)).pipe(Option.orElse(() => cachedParentOptions.get(parentKey) ?? Option.none()))
                                : Option.none<Record.ReadonlyRecord<string, unknown>>();
                        return { ...cfg, inheritedOptions, inheritedRaw: cfg.inherited };
                    });
                    return [resolvedConfigs, failures] as const;
                }),
            });
            const catalogs = Option.fromNullishOr(tree.isFile('pnpm-workspace.yaml') ? tree.read('pnpm-workspace.yaml', 'utf-8') : null).pipe(
                Option.flatMap((text) => Result.getSuccess(Yaml.parse(text))),
                Option.flatMap(decodePnpmWorkspace),
                Option.map(({ catalog = {}, catalogs: namedCatalogs = {} }): Catalogs => ({ defaultCatalog: catalog, namedCatalogs })),
            );
            const alignedGroupViolations: ConformanceViolation[] = Option.match(catalogs, {
                onNone: Array.empty,
                onSome: ({ defaultCatalog }) =>
                    Record.collect(ruleOptions.alignedGroups ?? {}, (group, patterns) => {
                        const versions = Record.collect(
                            Array.groupBy(
                                Record.toEntries(defaultCatalog).filter(([pkg]) => patterns.some((pattern) => posix.matchesGlob(pkg, pattern))),
                                ([, version]) => version,
                            ),
                            (version, entries) => `${version} (${entries.map(([pkg]) => pkg).join(', ')})`,
                        );
                        return versions.length > 1 ? [{ file: 'pnpm-workspace.yaml', message: `aligned catalog group "${group}" pins mismatched versions: ${versions.join('; ')}` }] : [];
                    }).flat(),
            });
            const configsByProject = Array.groupBy(configs, Struct.get('name'));
            const [manifests, manifestFailures] = Array.separate(
                nodes.flatMap((node) => {
                    const file = joinPathFragments(node.data.root, 'package.json');
                    return Option.fromNullishOr(tree.isFile(file) ? tree.read(file, 'utf-8') : null).pipe(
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
                ...alignedGroupViolations,
                ...configs.flatMap((entry) =>
                    check.tsconfig(tree.root, entry, rootBase !== undefined).map(({ message, fix }) => ({
                        sourceProject: entry.name,
                        file: entry.file,
                        message,
                        ...(fix !== undefined && { fixGeneratorData: fix }),
                    })),
                ),
                ...Array.dedupeWith(
                    configs.flatMap(({ name, root, parsed: { options } }) =>
                        Array.fromNullishOr(options.outDir)
                            .map((folder) => NxWorkspace.relativize(tree.root, folder))
                            .filter((outDir) => outDir !== NxWorkspace.normalizeRoot(root))
                            .map((outDir) => ({ sourceProject: name, file: joinPathFragments(outDir, 'package.json') })),
                    ),
                    (first, next) => first.sourceProject === next.sourceProject && first.file === next.file,
                )
                    .filter(({ file }) => tree.exists(file))
                    .map((found) => ({ ...found, message: 'sits in an outDir, where it breaks Node ESM package resolution' })),
                ...manifests.flatMap((entry) => {
                    const projectConfigs = configsByProject[entry.node.name] ?? [];
                    const produced = [
                        ...projectConfigs.flatMap(({ parsed: { options } }) => Array.fromNullishOr(options.outDir).map((folder) => [NxWorkspace.relativize(tree.root, folder)])),
                        ...Record.collect(entry.node.data.targets ?? {}, (target, { configurations = {} }) =>
                            [undefined, ...Record.keys(configurations)].map((configuration) => getOutputsForTargetAndConfiguration({ project: entry.node.name, target, ...(configuration !== undefined && { configuration }) }, {}, entry.node)),
                        ).flat(),
                    ];
                    return [...check.manifest(tree, entry, { ...ruleOptions, concreteConfigs: projectConfigs.filter(({ isConcrete }) => isConcrete), catalogs }), ...check.exports(tree, entry, { hasTsconfig: projectConfigs.length > 0, produced })].map(
                        ({ message, fix }: { readonly message: string; readonly fix?: typeof FixAction.Type }) => ({
                            sourceProject: entry.node.name,
                            file: entry.file,
                            message,
                            ...(fix !== undefined && { fixGeneratorData: fix }),
                        }),
                    );
                }),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.scoped, Effect.runPromise),
    fixGenerator: (tree, { violations }) => {
        const actions = violations.flatMap(({ fixGeneratorData }) => Option.toArray(decodeFixAction(fixGeneratorData)));
        const byFile = Array.groupBy(actions, Struct.get('file'));
        Record.toEntries(byFile).forEach(([file, fileActions]) => {
            Option.fromNullishOr(tree.isFile(file) ? tree.read(file, 'utf-8') : null).pipe(
                Option.map((text) => {
                    const dropEdits: readonly (readonly [(string | number)[], unknown])[] = fileActions.flatMap((action) => (action._tag === 'DropTsconfigPath' ? [[[...action.path], undefined] as const] : []));
                    const needsExportFix = fileActions.some((action) => action._tag === 'NormalizeExports');
                    const exportEdits: readonly (readonly [(string | number)[], unknown])[] = needsExportFix
                        ? Result.getSuccess(Result.try((): unknown => parseJson(text))).pipe(
                              Option.filter(isPlainRecord),
                              Option.map((parsed) => parsed['exports']),
                              Option.filter(isPlainRecord),
                              Option.map((exportsRecord) => {
                                  const entries = Record.toEntries(exportsRecord).filter(([key]) => key !== './package.json');
                                  const sorted = entries.toSorted(([first], [next]) => Order.String(first, next));
                                  const exportPath: (string | number)[] = ['exports'];
                                  return [[exportPath, Record.fromEntries([...sorted, ['./package.json', './package.json'] as const])] as const];
                              }),
                              Option.getOrElse(Array.empty<readonly [(string | number)[], unknown]>),
                          )
                        : [];
                    return { text, edits: [...dropEdits, ...exportEdits] };
                }),
                Option.filter(({ edits }) => edits.length > 0),
                Option.match({
                    onNone: Function.constVoid,
                    onSome: ({ text, edits }) => {
                        tree.write(file, NxWorkspace.editJson(text, edits));
                    },
                }),
            );
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
