import { dirname, join, posix, relative, resolve } from 'node:path';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, joinPathFragments, normalizePath, parseJson, type Tree } from '@nx/devkit';
import { paths } from '@rasm/nx/workspace/paths';
import { API, type CompilerOptions, ModuleKind, type ParsedCommandLine, ScriptTarget } from '@typescript/native/async';
import { Array, Cause, Effect, Equal, Formatter, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';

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
const DEP_FIELDS = ['dependencies', 'devDependencies', 'peerDependencies', 'optionalDependencies'] as const;
const DIST_EXT = { ts: 'js', tsx: 'js', mts: 'mjs', cts: 'cjs' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class PackageManifest extends Schema.Opaque<PackageManifest>()(
    Schema.Struct({
        name: Schema.optionalKey(Schema.String),
        description: Schema.optionalKey(Schema.String),
        type: Schema.optionalKey(Schema.String),
        main: Schema.optionalKey(Schema.String),
        module: Schema.optionalKey(Schema.String),
        types: Schema.optionalKey(Schema.String),
        typings: Schema.optionalKey(Schema.String),
        scripts: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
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
        peerDependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        optionalDependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)),
        nx: Schema.Struct({
            targets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
        }).pipe(Schema.optionalKey),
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const lower = (value: unknown): unknown => (Predicate.isString(value) ? value.toLowerCase() : value);

const TS_DEFAULT_OPTIONS: Record.ReadonlyRecord<string, (value: unknown, effective: CompilerOptions) => boolean> = {
    strict: (value) => value === true,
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

const exportTargets = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (target) => [target]),
        Match.when(Predicate.isReadonlyObject, (record) => Record.values(record).flatMap(exportTargets)),
        Match.orElse(Array.empty<string>),
    );

const toDistPath = (sourcePath: string): Option.Option<string> =>
    Option.fromNullishOr(SOURCE_EXPORT.exec(sourcePath)?.groups).pipe(
        Option.flatMap(({ stem, ext }) =>
            Option.all({
                stem: Option.fromUndefinedOr(stem),
                mapped: Option.fromUndefinedOr(ext === 'ts' || ext === 'tsx' || ext === 'mts' || ext === 'cts' ? DIST_EXT[ext] : undefined),
            }),
        ),
        Option.map(({ stem, mapped }) => `./dist/${stem}.${mapped}`),
    );

const isPassthroughExport = (key: string): boolean => PASSTHROUGH_EXPORTS.has(key) || /^\.\/[^*]+\.css$/u.test(key);

const isConditionalSubpath = (subpath: string, target: unknown): target is Record.ReadonlyRecord<string, string> => {
    const prefix = `${subpath}/`;
    return (
        isPlainRecord(target) &&
        Record.keys(target).length > 0 &&
        Record.values(target).every((entry) => Predicate.isString(entry) && entry.startsWith(prefix) && Option.isSome(toDistPath(entry)) && !entry.slice(prefix.length).includes('/'))
    );
};

const check = {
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
    config: (entry: {
        readonly name: string;
        readonly file: string;
        readonly raw: TsConfigRaw;
        readonly parsed: ParsedCommandLine;
        readonly effectiveOptions: Record.ReadonlyRecord<string, unknown>;
        readonly inheritedOptions: Option.Option<Record.ReadonlyRecord<string, unknown>>;
    }): readonly ConformanceViolation[] => {
        const { name, file, raw, parsed, effectiveOptions, inheritedOptions } = entry;
        const rawOptions = raw.compilerOptions ?? {};
        return [
            ...(rawOptions['composite'] === false ? [{ sourceProject: name, file, message: 'sets "composite": false, omit it or set "noEmit": true' }] : []),
            ...('paths' in rawOptions ? [{ sourceProject: name, file, message: 'declares compilerOptions.paths, resolve package subpaths through package.json instead' }] : []),
            ...(raw.files === undefined && raw.include?.length === 1 && raw.include[0] === '**/*' ? [{ sourceProject: name, file, message: 'states redundant include: ["**/*"], drop it' }] : []),
            ...Record.toEntries(rawOptions).flatMap(([key, value]) => {
                const inheritedValue = Option.flatMap(inheritedOptions, (inherited) => Option.fromUndefinedOr(inherited[key]));
                const redundant = Option.match(inheritedValue, {
                    onSome: (base) => Equal.equals(base, effectiveOptions[key]),
                    onNone: () => TS_DEFAULT_OPTIONS[key]?.(value, parsed.options) ?? false,
                });
                return redundant ? [{ sourceProject: name, file, message: `states redundant compilerOptions.${key}, drop it` }] : [];
            }),
            ...(collectStrings([raw.include, raw.exclude, raw.files, rawOptions['paths']]).some((item) => FORBIDDEN_PATH_REF.test(item)) ? [{ sourceProject: name, file, message: 'references forbidden src/, internal/, or index.ts path' }] : []),
        ];
    },
    manifest: (tree: Tree, entry: { readonly name: string; readonly root: string; readonly file: string; readonly manifest: PackageManifest; readonly targets: Record.ReadonlyRecord<string, unknown> }, concreteConfigs: readonly { readonly parsed: ParsedCommandLine }[]): readonly ConformanceViolation[] => {
        const { name, root, file, manifest, targets } = entry;
        const isRoot = root === '.';
        const webConcept = WEB_CONCEPT_ROOT.exec(root)?.groups?.['concept'];
        const concreteOmitsNode = concreteConfigs.every(({ parsed }) => !(parsed.options.types ?? []).includes('node'));
        const codegenCommands = [...Record.toEntries(manifest.nx?.targets ?? {}), ...Record.toEntries(targets)]
            .filter(([targetName]) => targetName === 'codegen' || targetName.startsWith('codegen--'))
            .flatMap(([, configuration]) => Option.toArray(Schema.decodeUnknownOption(TargetCommandShape)(configuration)))
            .flatMap(({ command, options, configurations }) => [
                ...Array.fromNullishOr(command),
                ...Array.fromNullishOr(options?.command),
                ...(options?.commands ?? []).flatMap((item) => (Predicate.isString(item) ? [item] : Array.fromNullishOr(item.command))),
                ...Record.values(configurations ?? {}).flatMap((nested) => [...Array.fromNullishOr(nested.command), ...(nested.commands ?? []).flatMap((item) => (Predicate.isString(item) ? [item] : Array.fromNullishOr(item.command)))]),
            ]);
        const hasNodeCodegen = codegenCommands.some((cmd) => NODE_CODEGEN.test(cmd));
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
                    (text) => [
                        ...(/\.\s*$/u.test(text) ? [{ sourceProject: name, file, message: 'description must not end with a period' }] : []),
                        ...(ARTICLE_OPENER.test(text.trimStart()) ? [{ sourceProject: name, file, message: 'description must not open with an article' }] : []),
                    ],
                ),
                Match.orElse(() => [{ sourceProject: name, file, message: 'omits package description' }]),
            ),
            ...(concreteConfigs.length > 0 && hasTypesNodeDev && concreteOmitsNode && !hasNodeCodegen ? [{ sourceProject: name, file, message: "omits 'node' from every concrete tsconfig and runs no node/tsdown codegen, drop @types/node from devDependencies" }] : []),
            ...(concreteConfigs.length > 0 && !hasTypesNodeAny && !concreteOmitsNode ? [{ sourceProject: name, file, message: "uses 'node' in tsconfig compilerOptions.types without @types/node in devDependencies" }] : []),
            ...(collectStrings([manifest.exports, manifest.imports, manifest.publishConfig, manifest.bin, manifest.files, manifest.sideEffects]).some((item) => FORBIDDEN_PATH_REF.test(item))
                ? [{ sourceProject: name, file, message: 'references forbidden src/, internal/, or index.ts path' }]
                : []),
        ];
    },
    exportsAndPublish: (tree: Tree, entry: { readonly name: string; readonly root: string; readonly file: string; readonly manifest: PackageManifest }, options: { readonly hasTsconfig: boolean; readonly produced: readonly string[] }): readonly ConformanceViolation[] => {
        const { name, root, file, manifest } = entry;
        const { hasTsconfig, produced } = options;
        const exportsRecord = isPlainRecord(manifest.exports) ? manifest.exports : undefined;
        const pubExportsRecord = isPlainRecord(manifest.publishConfig?.exports) ? manifest.publishConfig.exports : undefined;
        const importsRecord = isPlainRecord(manifest.imports) ? manifest.imports : undefined;
        const pubImportsRecord = isPlainRecord(manifest.publishConfig?.imports) ? manifest.publishConfig.imports : undefined;
        const isPrebuiltWasm = !hasTsconfig && exportsRecord !== undefined && Record.toEntries(exportsRecord).some(([key, target]) => key === './dist/*.wasm' || key === './dist/*.json' || (isPlainRecord(target) && Predicate.isString(target['default']) && target['default'].endsWith('.mjs')));
        const exportKeys = exportsRecord === undefined ? [] : Record.keys(exportsRecord);
        const nonManifestExportCount = exportKeys.filter((key) => key !== './package.json').length;
        const codeExportKeys = exportKeys.filter((key) => !isPassthroughExport(key));
        const unsortedCodeExports = codeExportKeys.some((key, index) => index > 0 && (codeExportKeys[index - 1] ?? '') > key);
        const packageJsonNotLast = exportKeys.includes('./package.json') && exportKeys.at(-1) !== './package.json';
        return [
            ...exportTargets(manifest.exports)
                .filter((target) => !target.includes('*'))
                .map((target) => joinPathFragments(root, target))
                .filter((target) => !tree.exists(target) && !produced.some((output) => paths.isContained(posix.relative(output, target))))
                .map((target) => ({ sourceProject: name, file, message: `exports names missing file ${target}` })),
            ...(exportsRecord !== undefined && exportsRecord['./package.json'] !== './package.json' ? [{ sourceProject: name, file, message: 'exports must expose "./package.json": "./package.json"' }] : []),
            ...(pubExportsRecord !== undefined && pubExportsRecord['./package.json'] !== './package.json' ? [{ sourceProject: name, file, message: 'publishConfig.exports must expose "./package.json": "./package.json"' }] : []),
            ...(unsortedCodeExports ? [{ sourceProject: name, file, message: 'exports keys must be sorted alphabetically' }] : []),
            ...(packageJsonNotLast ? [{ sourceProject: name, file, message: 'exports must place "./package.json" last' }] : []),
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
                                Match.orElse(() => (/^\.\/[^*]+$/u.test(key) && Predicate.isString(target) ? /^\.\/(?<stem>.+)\.(?:[cm]?ts|tsx)$/u.exec(target)?.groups?.['stem'] === key.slice(2) : /^\.\/[^*]+$/u.test(key) && isConditionalSubpath(key, target))),
                            );
                      return valid ? [] : [{ sourceProject: name, file, message: `export ${Formatter.formatJson(key)} violates closed 1:1 exports` }];
                  })),
            ...(manifest.publishConfig !== undefined && hasTsconfig && exportsRecord !== undefined && pubExportsRecord === undefined ? [{ sourceProject: name, file, message: 'publishConfig must define exports matching manifest exports' }] : []),
            ...(pubExportsRecord !== undefined && importsRecord !== undefined && pubImportsRecord === undefined ? [{ sourceProject: name, file, message: 'publishConfig must define imports matching manifest imports' }] : []),
            ...(['exports', 'imports'] as const).flatMap((field) => {
                const stated = field === 'exports' ? exportsRecord : importsRecord;
                const published = field === 'exports' ? pubExportsRecord : pubImportsRecord;
                return stated !== undefined && published !== undefined
                    ? new Set(Record.keys(stated))
                          .symmetricDifference(new Set(Record.keys(published)))
                          .values()
                          .map((subpath) => ({ sourceProject: name, file, message: `${field} and publishConfig.${field} disagree on subpath ${Formatter.formatJson(subpath)}` }))
                          .toArray()
                    : [];
            }),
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
                              Match.when(Predicate.isString, (value) => (key === '#/*' && value === './*.ts' ? published === './dist/*.js' : !value.endsWith('.ts') && published === value)),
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
            const parsedResults = yield* Effect.forEach(
                tsconfigEntries,
                ({ name, root, entry, file, fullPath }) =>
                    Effect.gen(function* () {
                        const read = yield* Effect.tryPromise({ try: () => api.readConfigFile(fullPath), catch: (cause) => new Cause.UnknownError(cause, `Failed to read ${file}`) });
                        const parsed = yield* Effect.tryPromise({ try: () => api.parseConfigFile(fullPath), catch: (cause) => new Cause.UnknownError(cause, `Failed to parse ${file}`) });
                        const failure = read.error ?? parsed.errors.find((diag) => diag.code !== 18_003);
                        const rawValue: unknown = parsed.raw ?? {};
                        const raw = yield* Option.match(Option.fromUndefinedOr(failure), {
                            onSome: (diag) => Effect.fail(diag.text),
                            onNone: () => Effect.fromResult(Schema.decodeUnknownResult(TsConfigRaw)(rawValue).pipe(Result.mapError((cause) => cause.message))),
                        });
                        const effectiveOptions = Schema.decodeUnknownOption(CompilerOptionsRecord)(parsed.options).pipe(Option.getOrElse(() => ({})));
                        const inheritedOptions = yield* Effect.when(
                            Effect.tryPromise({
                                try: () => api.parseJsonConfigFileContent({ extends: raw.extends }, { configDirectory: dirname(fullPath) }),
                                catch: (cause) => new Cause.UnknownError(cause, `Failed to resolve extends of ${file}`),
                            }).pipe(
                                Effect.map((base) => Schema.decodeUnknownOption(CompilerOptionsRecord)(base.options)),
                                Effect.orElseSucceed(Option.none<Record.ReadonlyRecord<string, unknown>>),
                            ),
                            Effect.succeed(raw.extends !== undefined && Record.keys(raw.compilerOptions ?? {}).length > 0),
                        ).pipe(Effect.map(Option.flatten));
                        return Result.succeed({
                            name,
                            root,
                            file,
                            parsed,
                            raw,
                            effectiveOptions,
                            inheritedOptions,
                            isSolution: raw.files?.length === 0,
                            isConcrete: entry !== 'tsconfig.base.json' && raw.files?.length !== 0,
                        });
                    }).pipe(Effect.catch((error) => Effect.succeed(Result.fail({ sourceProject: name, file, message: `does not parse as a tsconfig, ${Predicate.isString(error) ? error : error.message}` })))),
                { concurrency: 'unbounded' },
            );
            const [configs, configFailures] = Array.separate(parsedResults);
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
                        Option.fromNullishOr(tree.read(file, 'utf-8')).pipe(
                            Result.fromOption(() => `cannot read ${file}`),
                            Result.flatMap((text) => Result.try({ try: (): unknown => parseJson(text), catch: (cause) => (Error.isError(cause) ? cause.message : Formatter.format(cause)) })),
                            Result.flatMap((parsed) => Schema.decodeUnknownResult(PackageManifest)(parsed).pipe(Result.mapError((cause) => cause.message))),
                            Result.mapError((reason) => ({ sourceProject: name, file, message: `does not parse as a package manifest, ${reason}` })),
                            Result.map((manifest) => ({ name, root, file, manifest, targets })),
                        ),
                    ),
            );
            const violations: ConformanceViolation[] = [
                ...configFailures,
                ...manifestFailures,
                ...configs.flatMap((entry) => [...check.exclude(tree.root, entry), ...check.config(entry)]),
                ...Array.dedupe(
                    configs.flatMap(
                        ({
                            name,
                            root,
                            parsed: {
                                options: { outDir },
                            },
                        }) =>
                            Array.fromNullishOr(outDir)
                                .map((folder) => ({ outDirRel: paths.normalizeRoot(relative(tree.root, folder)), folder }))
                                .filter(({ outDirRel }) => outDirRel !== paths.normalizeRoot(root))
                                .map(({ folder }) => ({ sourceProject: name, file: normalizePath(relative(tree.root, join(folder, 'package.json'))) })),
                    ),
                )
                    .filter(({ file }) => tree.exists(file))
                    .map((found) => ({ ...found, message: 'sits in an outDir, where it breaks Node ESM package resolution' })),
                ...manifests.flatMap((entry) => [
                    ...check.manifest(
                        tree,
                        entry,
                        (configsByProject[entry.name] ?? []).filter(({ isConcrete }) => isConcrete),
                    ),
                    ...check.exportsAndPublish(tree, entry, { hasTsconfig: (configsByProject[entry.name] ?? []).length > 0, produced: producedByProject.get(entry.name) ?? [] }),
                ]),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.scoped, Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
