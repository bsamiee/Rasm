import { basename, join, posix, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { type CreateNodesResult, DependencyType, detectPackageManager, hashArray, normalizePath, type RawProjectGraphDependency, readJsonFile } from '@nx/devkit';
import { getCatalogManager, getLockFileName, hashFile, isRelativePath } from '@nx/devkit/internal';
import { globbed, inside } from '@rasm/nx/files';
import { caching, infer } from '@rasm/nx/inference';
import { Array, Cause, Effect, FileSystem, flow, Function, Match, Option, Predicate, Record, Result, Schema, Stream, Struct } from 'effect';
import npa from 'npm-package-arg';
import { CONFIG, Declared, inferProgram, readPrograms } from '#/programs';
import { inferTarball, inferWorker, inferWorkspace, installed, MANIFEST, readWorker } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

interface Oxlintrc {
    readonly extends?: readonly (string | Oxlintrc)[];
    readonly jsPlugins?: typeof Plugins.Type;
    readonly overrides?: readonly { readonly jsPlugins?: typeof Plugins.Type }[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const OXLINT = { files: '**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}', configs: ['.oxlintrc.json', '.oxlintrc.jsonc', 'oxlint.config.ts', 'oxlint.config.mts'], backends: ['tsrs', 'oxlint-tsgolint'] } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Plugins = Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr);
const Oxlintrc = Schema.Struct({
    extends: Schema.Union([Schema.String, Schema.suspend((): Schema.Codec<Oxlintrc> => Oxlintrc)]).pipe(Schema.Array, Schema.optionalKey),
    jsPlugins: Schema.optionalKey(Plugins),
    overrides: Schema.Struct({ jsPlugins: Schema.optionalKey(Plugins) }).pipe(Schema.Array, Schema.optionalKey),
});

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.String),
    compiler: Schema.String.pipe(Schema.withDecodingDefaultKey(Effect.succeed('typescript'))),
    patches: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    knipConfig: Schema.optionalKey(Schema.String),
    supported: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const flattened = (read: Oxlintrc): readonly Oxlintrc[] => [read, ...(read.extends ?? []).flatMap((base) => (Predicate.isString(base) ? [] : flattened(base)))];

const oxlinted = Effect.fnUntraced(function* (workspaceRoot: string, roots: readonly string[]) {
    const nested = roots.filter((root) => root !== '.');
    const [configs, unowned] = yield* Effect.all(
        [
            globbed(
                workspaceRoot,
                OXLINT.configs.map((name) => posix.join('**', name)),
            ),
            globbed(
                workspaceRoot,
                [OXLINT.files],
                nested.map((root) => posix.join(root, '**')),
            ),
        ],
        { concurrency: 'unbounded' },
    );
    const parsed = (config: string) => {
        const at = join(workspaceRoot, config);
        const unparsed = (cause: unknown) => new Cause.UnknownError(cause, `${config} does not parse as an oxlint configuration`);
        const exported = /\.jsonc?$/u.test(config)
            ? Effect.try({ try: () => readJsonFile<object>(at), catch: unparsed })
            : Effect.fromNullishOr(hashFile(at)).pipe(
                  Effect.flatMap((hash) => Effect.tryPromise({ try: (): Promise<{ readonly default: unknown }> => import(new URL(`?cache=${hash}`, pathToFileURL(at)).href), catch: unparsed })),
                  Effect.map(Struct.get('default')),
              );
        return Effect.map(Effect.flatMap(exported, Schema.decodeUnknownEffect(Oxlintrc)), (read) => {
            const held = flattened(read);
            const [local, named] = Array.partition(
                held.flatMap(({ jsPlugins, overrides = [] }) => [jsPlugins, ...overrides.map(Struct.get('jsPlugins'))]).flatMap((plugins) => plugins ?? []),
                (plugin) => {
                    const specifier = Predicate.isString(plugin) ? plugin : plugin.specifier;
                    return isRelativePath(specifier) ? Result.succeed(posix.join(posix.dirname(config), specifier)) : Result.fail(npa(specifier).name ?? specifier);
                },
            );
            return { files: [config, ...local], named, bases: held.flatMap(({ extends: bases = [] }) => bases.filter(Predicate.isString)).map((base) => posix.join(posix.dirname(config), base)) };
        });
    };
    const reached = Effect.fnUntraced(function* ({ pending, seen }: { readonly pending: readonly string[]; readonly seen: ReadonlySet<string> }) {
        const found = yield* Effect.forEach(pending, parsed);
        const next = Array.dedupe(found.flatMap(Struct.get('bases'))).filter((at) => !seen.has(at));
        return [found, Option.liftPredicate({ pending: next, seen: new Set([...seen, ...next]) }, () => next.length > 0)] as const;
    });
    const governing = yield* Effect.forEach(configs, (config) => Effect.map(Stream.runCollect(Stream.paginate({ pending: [config], seen: new Set([config]) }, reached)), (chain) => ({ config, files: chain.flatMap(Struct.get('files')), named: chain.flatMap(Struct.get('named')) })));
    const backends = OXLINT.backends.filter((name) => Option.isSome(installed(name, join(workspaceRoot, MANIFEST))));
    return (root: string) => {
        const held = governing.filter(({ config }) => root === '.' || inside(posix.dirname(config))(root) || inside(root)(config));
        return {
            paths: root === '.' ? unowned : ['.'],
            nested: root === '.' ? [] : nested.filter((at) => at !== root && inside(root)(at)).map((at) => posix.relative(root, at)),
            inputs: [...Array.cartesianWith(['{workspaceRoot}'], [...(root === '.' ? unowned : []), ...held.flatMap(Struct.get('files'))], posix.join), ...(root === '.' ? [] : [posix.join('{projectRoot}', OXLINT.files)])],
            packages: Array.dedupe(['oxlint', ...backends, ...held.flatMap(Struct.get('named'))]),
        };
    };
});

const readAliases = Effect.fnUntraced(function* (workspaceRoot: string, manifests: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const read = yield* Effect.forEach(manifests, (file) => Effect.map(fs.readFileString(join(workspaceRoot, file)), (text) => ({ file, ...Option.getOrUndefined(Schema.decodeOption(Declared)(text)) })), { concurrency: 'unbounded' });
    const names = new Map(read.map(({ file, name }) => [posix.dirname(file), name] as const));
    const declared = read.flatMap(({ file, dependencies, devDependencies, optionalDependencies, peerDependencies }) => Struct.keys({ ...dependencies, ...devDependencies, ...optionalDependencies, ...peerDependencies }).map((name) => ({ file, name })));
    return yield* Effect.filterMapEffect(
        declared,
        ({ file, name }) =>
            fs.realPath(join(workspaceRoot, posix.dirname(file), 'node_modules', name)).pipe(
                Effect.map((real) => normalizePath(relative(workspaceRoot, real))),
                Effect.map((target) => (names.has(target) && names.get(target) !== name ? Result.succeed<RawProjectGraphDependency>({ source: posix.dirname(file), target, type: DependencyType.static, sourceFile: file }) : Result.failVoid)),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
            ),
        { concurrency: 'unbounded' },
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, `**/{${CONFIG},${MANIFEST},project.json}`, Options, function* (files, settings, workspace) {
    const { workspaceRoot, exec } = workspace;
    const listed = new Set(files);
    const base = join(workspaceRoot, MANIFEST);
    const held = new Set(Array.dedupe(files.map(posix.dirname)).filter((root) => root !== '.' && workspace.holds(root)));
    const workers = yield* globbed(workspaceRoot, ['**/cloudflare.config.ts']);
    const nested = [...files, ...workers].filter((file) => basename(file) !== 'project.json' && (file === MANIFEST || (file === CONFIG && listed.has(MANIFEST)) || held.has(posix.dirname(file))));
    const manifests = nested.filter((file) => basename(file) === MANIFEST);
    const manager = detectPackageManager(workspaceRoot);
    const aliases = yield* caching<{ readonly sources: readonly string[]; readonly edges: RawProjectGraphDependency[] }>({ name: 'typescript-aliases.hash', modules: [import.meta.url] });
    const { edges } = yield* aliases.recall(
        hashArray(manifests),
        Effect.map(readAliases(workspaceRoot, manifests), (found) => ({ sources: [getLockFileName(manager), ...(getCatalogManager(workspaceRoot)?.getCatalogDefinitionFilePaths() ?? []), ...manifests], edges: found })),
    );
    yield* workspace.link(() => edges);
    const configured = yield* caching<Effect.Success<ReturnType<typeof readWorker>>>({ name: 'typescript-cloudflare.hash', modules: [import.meta.resolve('#/workspace')] });
    const programs = yield* readPrograms(workspaceRoot, settings.compiler, settings, held, nested);
    const linters = Array.filterMap([...programs], ([config, program]) => (Result.isSuccess(program) && Array.isReadonlyArrayNonEmpty(program.success.commands) ? Result.succeed(posix.dirname(config)) : Result.failVoid));
    const oxlint = yield* Effect.transposeOption(Option.as(installed('oxlint', base), oxlinted(workspaceRoot, linters)));
    const compile = inferProgram([settings.compiler, ...settings.patches], Option.isSome(installed('@nx/js', base)), exec);
    const pack = inferTarball(manager, settings.outputPath, workspaceRoot, exec);
    return yield* workspace.forEach(
        nested,
        Effect.fnUntraced(function* (file) {
            const root = posix.dirname(file);
            const project = yield* Match.value({ file, name: basename(file) }).pipe(
                Match.when({ file: MANIFEST }, () => Effect.asSome(inferWorkspace(workspaceRoot, exec, manager, settings))),
                Match.when({ name: CONFIG }, () => Effect.fromNullishOr(programs.get(file)).pipe(Effect.flatMap(Effect.fromResult), Effect.map(compile(root, Option.map(oxlint, Function.apply(root)))))),
                Match.when({ name: MANIFEST }, () => pack(root)),
                Match.orElse(() => Effect.transposeOption(Option.as(installed('cf', join(workspaceRoot, file)), Effect.map(configured.recall(file, readWorker(workspaceRoot, file)), flow(Struct.get('sources'), inferWorker(workspaceRoot, exec, file)))))),
            );
            return { projects: Record.getSomes<string, NonNullable<CreateNodesResult['projects']>[string]>({ [root]: project }) };
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
