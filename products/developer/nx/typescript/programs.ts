import { createRequire } from 'node:module';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { normalizePath, type ProjectConfiguration, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getCatalogManager, globWithWorkspaceContext, hashFile, isRelativePath, type ProjectRootMappings, quoteShellArg } from '@nx/devkit/internal';
import { type Anchor, caching, inside, projected, required, type Stated, tokened, type Verbs, within } from '@rasm/nx/inference';
import type { API, ParsedCommandLine } from '@typescript/native/sync';
import { Array, Cause, Effect, FileSystem, Function, flow, Glob, Option, type PlatformError, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { MANIFEST } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

type Resolved = Result.Result.Success<ReturnType<typeof resolved>>;
type Program = Resolved & { readonly ignored: readonly string[]; readonly folder: string; readonly installed: readonly string[] };
type Solution = Result.Result.Success<Effect.Success<ReturnType<typeof solved>>[number][1]>;
interface Lint {
    readonly paths: readonly string[];
    readonly nested: readonly string[];
    readonly inputs: NonNullable<TargetConfiguration['inputs']>;
    readonly packages: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONFIG = 'tsconfig.json';
const READ = '{ts,tsx,mts,cts,js,jsx,mjs,cjs,json}';

// --- [MODELS] --------------------------------------------------------------------------

const Declared = Schema.fromJsonString(Schema.Struct(Struct.Record(['dependencies', 'devDependencies', 'optionalDependencies', 'peerDependencies'], Schema.optionalKey(Schema.Record(Schema.String, Schema.String))))).annotate({
    description: "The dependency fields of a project's package.json, each name linked under the project's node_modules by the package manager",
});
const Raw = Schema.Struct({ extends: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])), files: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey), include: Schema.String.pipe(Schema.Array, Schema.optionalKey) }).annotate({
    description:
        'The extends, files, and include fields of a tsconfig file as written: an extends package specifier resolves through node_modules where it is neither relative nor absolute, and a file the workspace gains joins the program where an include pattern matches it, include defaulting to **/* where neither field is set',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const included = (from: string, raw: unknown): readonly string[] =>
    Option.match(Schema.decodeUnknownOption(Raw)(raw), {
        onNone: () => [posix.join(from, `**/*.${READ}`)],
        onSome: ({ files, include = files === undefined ? ['**/*'] : [] }) =>
            include.flatMap((pattern) => {
                const base = Array.takeWhile(pattern.split('/'), (segment) => Glob.escape(segment) === segment).join('/');
                return base === pattern ? [posix.join(from, pattern), posix.join(from, pattern, `**/*.${READ}`)] : [posix.join(from, base, `**/*.${READ}`)];
            }),
    });

const referenced = ({ projectReferences = [] }: ParsedCommandLine) => projectReferences.map(({ path: at }) => (extname(at) === '.json' ? at : join(at, CONFIG)));

const connected = Effect.fnUntraced(function* (workspaceRoot: string, compiler: string, from: string) {
    const native = yield* Effect.tryPromise({ try: (): Promise<{ readonly API: typeof API }> => import(pathToFileURL(createRequire(resolve(workspaceRoot, from)).resolve(`${compiler}/sync`)).href), catch: (cause) => new Cause.UnknownError(cause, `${workspaceRoot} resolves no ${compiler}/sync`) });
    return yield* Effect.acquireDisposable(Effect.sync(() => new native.API({ cwd: workspaceRoot })));
});

const solved = Effect.fnUntraced(function* (workspaceRoot: string, compiler: string, owners: ProjectRootMappings, configs: Array.NonEmptyReadonlyArray<string>) {
    const unopened = (cause: unknown) => new Cause.UnknownError(cause, `${compiler}/sync opens no snapshot of ${workspaceRoot}`);
    const api = yield* connected(workspaceRoot, compiler, Array.headNonEmpty(configs));
    const fs = yield* FileSystem.FileSystem;
    const linked = (at: string) => UndefinedOr.liftThrowable((file: string) => referenced(api.parseConfigFile(file)))(at) ?? [];
    const reached = (pending: readonly string[], seen: ReadonlySet<string>): ReadonlySet<string> =>
        Array.match(
            pending.filter((at) => !seen.has(at)),
            { onEmpty: () => seen, onNonEmpty: (fresh) => reached(fresh.flatMap(linked), new Set([...seen, ...fresh])) },
        );
    const parsed = (config: string) => {
        const file = resolve(workspaceRoot, config);
        const read = api.parseConfigFile(file);
        const [owned, external] = Array.partition(referenced(read), (at) => Result.liftPredicate(at, () => (findProjectForPath(relative(workspaceRoot, at), owners) ?? '.') === dirname(config), Function.identity));
        return { entry: { file, parsed: read, chain: [file], loaded: read.fileNames }, owned, external: [...reached([...(Array.isReadonlyArrayEmpty(read.fileNames) ? [] : external), ...owned.flatMap(linked)], new Set([file, ...owned]))].filter((at) => !(at === file || owned.includes(at))) };
    };
    const reads = configs.map((config) => [config, Result.try({ try: () => parsed(config), catch: (cause) => new Cause.UnknownError(cause, `${config} does not parse as a tsconfig`) })] as const);
    const files = yield* Effect.filter(Array.dedupe(Array.getSuccesses(reads.map(([, read]) => read)).flatMap(({ entry, owned, external }) => [entry.file, ...owned, ...external])), (at) => fs.exists(at));
    const snapshot = yield* Effect.acquireDisposable(Effect.try({ try: () => api.createSnapshot({ openProjects: files }), catch: unopened }));
    const configured = (file: string) => Option.map(Option.fromNullishOr(snapshot.getConfiguredProject(file)), (project) => [file, { file, parsed: project.parsedCommandLine, chain: project.program.getConfigFileNames(), loaded: project.program.getSourceFileNames() }] as const);
    const opened = new Map(yield* Effect.try({ try: () => Array.getSomes(files.map(configured)), catch: unopened }));
    const members = (listed: readonly string[]) => Array.getSomes(listed.map((file) => Option.fromUndefinedOr(opened.get(file))));
    return reads.map(([config, read]) => [config, Result.map(read, ({ entry, owned, external }) => ({ config, entry: opened.get(entry.file) ?? entry, members: members(owned), external: members(external), absent: Array.difference([...owned, ...external], [...opened.keys()]) }))] as const);
}, Effect.scoped);

const resolved = (workspaceRoot: string, solution: Effect.Success<ReturnType<typeof solved>>[number][1]) =>
    Result.map(solution, ({ config, entry, members, external, absent }) => {
        const folder = join(workspaceRoot, dirname(config));
        const local = (at: string) => normalizePath(relative(workspaceRoot, at));
        const holding = [entry, ...members].filter(({ parsed }) => parsed.fileNames.length > 0);
        const declared = new Set(external.flatMap(({ parsed }) => parsed.fileNames).filter((at) => !/\.(?:d\.[cm]?ts|json)$/u.test(at)));
        const checked = entry.parsed.fileNames.length > 0 || (Array.isReadonlyArrayEmpty(holding) && Array.isReadonlyArrayEmpty(entry.parsed.projectReferences ?? [])) ? [entry] : holding;
        const configs = checked.map(({ file }) => relative(folder, file));
        const placed = holding.map(({ file, loaded, parsed: { options, projectReferences = [] } }) => {
            const offset = options.outDir === undefined || options.rootDir === undefined ? '.' : relative(options.rootDir, dirname(file));
            const base = join(options.outDir ?? dirname(file), inside('.')(offset) ? offset : '.');
            const scripts = options.emitDeclarationOnly === true ? [] : [join(base, `**/*.{js,cjs,mjs,jsx}${options.sourceMap === true ? '{,.map}' : ''}`), ...(loaded.some((at) => extname(at) === '.json') ? [join(base, '**/*.json')] : [])];
            const declarations = options.declaration === true || options.composite === true ? [join(options.declarationDir ?? base, `**/*.{d.ts,d.cts,d.mts}${options.declarationMap === true ? '{,.map}' : ''}`)] : [];
            return {
                emitted: options.noEmit === true ? [] : [...scripts, ...declarations].map(local),
                informed: options.incremental === true || options.composite === true || projectReferences.length > 0 ? [local(options.tsBuildInfoFile ?? join(resolve(options.outDir ?? dirname(file), offset), `${basename(file, '.json')}.tsbuildinfo`))] : [],
            };
        });
        return {
            absent: absent.map(local),
            included: [entry, ...members].flatMap(({ file, parsed: { raw } }) => included(local(dirname(file)), raw)),
            commands: Array.zipWith(checked, configs, ({ parsed: { projectReferences = [] } }, at) => ['tsc', ...(projectReferences.length > 0 ? ['--build'] : []), ...[at].filter((named) => named !== CONFIG).flatMap((named) => (projectReferences.length > 0 ? [named] : ['-p', named]))].map(quoteShellArg).join(' ')),
            outputs: Array.dedupe(placed.flatMap(({ emitted }) => emitted)),
            informed: Array.dedupe(placed.flatMap(({ informed }) => informed)),
            chain: entry.chain.map(local).filter(within),
            sources: Array.dedupe([...[entry, ...holding].flatMap(({ chain, parsed, loaded }) => [...chain, ...parsed.fileNames, ...loaded.filter((at) => !declared.has(at))]), ...external.flatMap(({ chain }) => chain)].map(local)).filter(within),
        };
    });

const linked = Effect.fnUntraced(function* (workspaceRoot: string, config: string, parsed: readonly ParsedCommandLine[]) {
    const manifest = join(workspaceRoot, dirname(config), MANIFEST);
    const catalogs = getCatalogManager(workspaceRoot);
    const declared = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(manifest)).pipe(
        Effect.flatMap(Schema.decodeEffect(Declared)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed<typeof Declared.Type>({})),
    );
    const local = Object.values(declared)
        .flatMap((fields) => Record.collect(fields, (name, spec) => [name, catalogs?.isCatalogReference(spec) === true ? catalogs.resolveCatalogReference(workspaceRoot, name, spec) : spec] as const))
        .filter(([, spec]) => spec?.startsWith('workspace:') === true);
    const extended = parsed.flatMap(({ raw }) => Option.match(Schema.decodeUnknownOption(Raw)(raw), { onNone: () => [], onSome: (read) => Array.ensure(read.extends ?? []) })).filter((spec) => !isRelativePath(spec) && !isAbsolute(spec));
    return (yield* required([...local.map(([name]) => [name, manifest] as const), ...extended.map((spec) => [spec, join(workspaceRoot, config)] as const)])).installed;
});

const completed = Effect.fnUntraced(function* (workspaceRoot: string, tracked: ReadonlySet<string>, config: string, { entry, members }: Solution, value: Resolved) {
    const installed = yield* linked(workspaceRoot, config, [entry, ...members].map(Struct.get('parsed')));
    return { ...value, installed, folder: dirname(config), ignored: value.sources.filter((at) => !tracked.has(at)) };
});

const reading = (workspaceRoot: string, compiler: string, owners: ProjectRootMappings) =>
    Effect.fnUntraced(function* (missed: Array.NonEmptyReadonlyArray<string>) {
        const programs = (yield* solved(workspaceRoot, compiler, owners, missed)).map(([config, solution]) => ({ config, solution, program: resolved(workspaceRoot, solution) }));
        const sources = Array.dedupe(Array.getSuccesses(programs.map(Struct.get('program'))).flatMap(Struct.get('sources')));
        const tracked = new Set(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, sources)));
        const results = yield* Effect.forEach(
            programs,
            ({ config, solution, program }): Effect.Effect<Result.Result<Program, Cause.UnknownError>, PlatformError.PlatformError | Schema.SchemaError, FileSystem.FileSystem> =>
                Result.match(Result.all([solution, program]), {
                    onFailure: flow(Result.fail, Effect.succeed),
                    onSuccess: ([held, value]) => Effect.map(completed(workspaceRoot, tracked, config, held, value), Result.succeed),
                }),
            { concurrency: 'unbounded' },
        );
        return new Map(Array.zip(programs.map(Struct.get('config')), results));
    });

const programmed = Effect.fnUntraced(function* (workspaceRoot: string, compiler: string, options: unknown, roots: ReadonlySet<string>, files: readonly string[]) {
    const pass = yield* caching<Program>({
        name: 'typescript.hash',
        modules: [import.meta.url],
        options,
        extra: Effect.fnUntraced(function* ({ folder, included: patterns, absent, ignored }: Program) {
            const listed = yield* Array.match([...patterns, ...absent], { onEmpty: () => Effect.succeed([]), onNonEmpty: (globs) => Effect.promise(() => globWithWorkspaceContext(workspaceRoot, globs)) });
            return [...Array.fromNullishOr(hashFile(join(workspaceRoot, folder, MANIFEST))), ...listed, ...ignored.flatMap((at) => [at, ...Array.fromNullishOr(hashFile(join(workspaceRoot, at)))])];
        }),
    });
    return yield* pass.recallAll(
        files.filter((file) => basename(file) === CONFIG),
        reading(workspaceRoot, compiler, new Map([...roots].map((root) => [root, root] as const))),
    );
});

const compiled =
    (root: string, stated: Stated, packages: readonly string[], linted: boolean, synced: boolean, anchor: Anchor, lint: Option.Option<Lint>) =>
    ({ commands, outputs, informed, sources, ignored }: Program): Option.Option<ProjectConfiguration> => {
        const [token, unlisted] = [tokened(root), new Set(Array.cartesianWith(['{workspaceRoot}'], ignored, posix.join))];
        const typed = {
            dependsOn: ['codegen--*', '^codegen--*', 'typegen--*', '^typegen--*', '^build--tsc'],
            inputs: [
                ...Array.dedupe(Array.cartesianWith(['{workspaceRoot}'], [posix.join(root, MANIFEST), ...sources], posix.join)).map((fileset) => (unlisted.has(fileset) ? { fileset, includeIgnored: true } : fileset)),
                `^{projectRoot}/${MANIFEST}`,
                { dependentTasksOutputFiles: '**/*.{d.ts,d.cts,d.mts}', transitive: true },
            ],
        } satisfies TargetConfiguration;
        const tsc = {
            executor: 'nx:run-commands',
            options: { commands, cwd: root, parallel: false },
            dependsOn: typed.dependsOn,
            cache: true,
            inputs: [...typed.inputs, { externalDependencies: [...packages] }],
            ...(synced && { syncGenerators: ['@nx/js:typescript-sync'] }),
        } satisfies TargetConfiguration;
        const scope = root === '.' ? 'the files no other project folder holding a TypeScript program contains' : 'the files of the project folder';
        const oxlint = Option.match(lint, {
            onNone: (): Verbs => ({}),
            onSome: ({ paths, nested, inputs, packages: linters }): Verbs => {
                const argv = ['oxlint', '--deny-warnings', ...nested.flatMap((at) => ['--ignore-pattern', posix.join(at, '**')]), ...paths];
                const help = { command: `${anchor.exec} oxlint --help`, example: { args: ['--type-check'] } };
                const run = { options: { cwd: root }, dependsOn: typed.dependsOn, inputs: [...typed.inputs, ...inputs, { externalDependencies: [...linters] }] };
                return {
                    check: {
                        oxlint: {
                            command: argv.map(quoteShellArg).join(' '),
                            ...run,
                            cache: true,
                            outputs: [],
                            metadata: { technologies: ['oxlint'], description: `Lints ${scope} with oxlint, its type-aware rules reading the programs of each file's tsconfig.json and warnings failing through --deny-warnings`, help },
                        },
                    },
                    fix: { oxlint: { command: [...argv, '--fix'].map(quoteShellArg).join(' '), ...run, metadata: { technologies: ['oxlint'], description: `Applies the oxlint fixes to ${scope} with oxlint --fix`, help } } },
                };
            },
        });
        const verbs: Verbs = Array.match(outputs, {
            onEmpty: () => ({
                check: { tsc: { ...tsc, outputs: informed.map(token), metadata: { description: 'Type-checks every program of the project with tsc', help: { command: `${anchor.exec} tsc --help`, example: { args: ['--extendedDiagnostics'] } } } } },
            }),
            onNonEmpty: (written) => ({
                build: { tsc: { ...tsc, outputs: Array.dedupe([...written, ...informed]).map(token), metadata: { description: 'Emits JavaScript and declarations with tsc, type-checking every program it builds', help: { command: `${anchor.exec} tsc --help`, example: { args: ['--listEmittedFiles'] } } } } },
                check: {
                    tsc: { executor: 'nx:noop', dependsOn: ['build--tsc'], inputs: tsc.inputs, metadata: { description: 'Type-checks through the build--tsc compile with tsc', help: { command: `${anchor.exec} tsc --help`, example: { args: ['--extendedDiagnostics'] } } } },
                    ...(linted && {
                        publint: {
                            command: 'publint --strict',
                            options: { cwd: root },
                            dependsOn: ['build--*'],
                            cache: true,
                            inputs: ['default', { dependentTasksOutputFiles: '**/*' }, { externalDependencies: ['publint'] }],
                            outputs: [],
                            metadata: { description: 'Lints the tarball the package manager packs against its package.json with publint, warnings failing through --strict', help: { command: `${anchor.exec} publint run --help`, example: { args: ['--level', 'warning'] } } },
                        },
                    }),
                },
            }),
        });
        return Option.as(
            Option.liftPredicate(commands, Array.isReadonlyArrayNonEmpty),
            projected(
                root,
                'typescript',
                Record.union(verbs, oxlint, (compiles, lints) => ({ ...compiles, ...lints })),
                stated,
                anchor,
            ),
        );
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { compiled, CONFIG, connected, Declared, type Lint, programmed };
