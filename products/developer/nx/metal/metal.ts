import { existsSync, globSync, mkdtempDisposableSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { availableParallelism, tmpdir } from 'node:os';
import { dirname, extname, join, matchesGlob, relative, resolve, sep } from 'node:path';
import process from 'node:process';
import { text } from 'node:stream/consumers';
import { debuglog, parseArgs } from 'node:util';
import { escapeGlob } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Effect, Graph, Number, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { hashMultiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';

// --- [TYPES] ---------------------------------------------------------------------------

interface ShaderGroup {
    readonly name?: string;
    readonly root?: string;
    readonly units: readonly string[];
    readonly includes: readonly string[];
    readonly headers: readonly string[];
}

type CompilerEnvironment = Record.ReadonlyRecord<(typeof ENVIRONMENT)[number], string | undefined>;
type MetalManifest = typeof DumpedManifest.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const INCLUDE_ENVIRONMENT = ['CPATH', 'CPLUS_INCLUDE_PATH'] as const;
const COMPILER_OPTIONS = ['TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET'] as const;
const ENVIRONMENT = [...INCLUDE_ENVIRONMENT, 'DEVELOPER_DIR', ...COMPILER_OPTIONS] as const;
const DEFAULT_SOURCE_DIRS = ['Sources', 'Source', 'src', 'srcs'] as const;
const SPECIAL_DIRS: Record.ReadonlyRecord<string, string> = { test: 'Tests', plugin: 'Plugins' };
const SPECIAL_MODULES: Record.ReadonlyRecord<string, 'SystemLibraryTarget' | 'PluginTarget'> = { system: 'SystemLibraryTarget', plugin: 'PluginTarget' };
const CLANG_EXTENSIONS = new Set(['.c', '.m', '.mm', '.C', '.cc', '.cp', '.cpp', '.cxx', '.c++', '.cppm', '.ixx', '.h', '.H', '.hh', '.hpp', '.hxx', '.h++']);
const DEFINITION = /^define [^@]*@(?<name>"[^"]+"|[\w$.]+)\([^\n]* !dbg (?<scope>!\d+) [\s\S]+?^\}/gmv;
const CALL = /\bcall\b[^\n@]*@(?<name>"[^"]+"|[\w$.]+)\(/gv;
const SUBPROGRAM = /^(?<scope>!\d+) = distinct !DISubprogram\([^\n]*? file: (?<file>!\d+), line: (?<line>\d+)/gmv;
const SOURCE = /^(?<file>!\d+) = !DIFile\(filename: "(?<path>[^"]+)"/gmv;
const DIAGNOSTIC_SPLIT = /(?<!^In file included from [^\n\r\u{2028}\u{2029}]*(?:\r\n|[\n\r\u{2028}\u{2029}]))(?=^(?:In file included from |[^\n\r\u{2028}\u{2029}]+:\d+:\d+: (?:fatal )?(?:error|warning): |\d+ (?:error|warning)s? generated\.$))/mv;
const debug = debuglog('metal');

// --- [MODELS] --------------------------------------------------------------------------

const Strings = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const DependencyTuple = Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.Unknown]), [Schema.Unknown]);
const DumpedManifest = Schema.Struct({
    targets: Schema.Array(
        Schema.Struct({
            name: Schema.String,
            type: Schema.String,
            path: Schema.String.pipe(Schema.NullOr, Schema.optionalKey),
            exclude: Strings,
            publicHeadersPath: Schema.String.pipe(Schema.NullOr, Schema.optionalKey),
            settings: Schema.Array(Schema.Struct({ kind: Schema.Struct({ headerSearchPath: Schema.Struct({ value: Schema.String }).pipe(Schema.encodeKeys({ value: '_0' }), Schema.optionalKey) }) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            dependencies: Schema.Array(Schema.Struct({ byName: Schema.optionalKey(DependencyTuple), target: Schema.optionalKey(DependencyTuple) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            pluginUsages: Schema.Struct({ plugin: Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown]).pipe(Schema.optionalKey) }).pipe(Schema.Array, Schema.NullOr, Schema.withDecodingDefaultKey(Effect.succeed(null))),
        }),
    ),
}).pipe(Schema.fromJsonString);
const decodeManifest = Schema.decodeEffect(DumpedManifest);
const decodeSlots = Schema.decodeUnknownOption(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const mutableSearch = (environment: CompilerEnvironment) => INCLUDE_ENVIRONMENT.some((name) => Boolean(environment[name]));
const under = (at: string, root: string) => at === root || at.startsWith(`${root}${sep}`);
const splitNullPaths = (cwd: string, value: string) =>
    value
        .split('\0')
        .filter(Boolean)
        .map((at) => relative(cwd, resolve(cwd, at)));

const parseDependencyRules = (cwd: string, files: readonly string[], report: string) => {
    const units = report.split(/^shader: /mv).slice(1);
    const entries = units.map((unit) =>
        unit
            .split('\n\n')
            .slice(1)
            .map((rule) =>
                relative(
                    cwd,
                    resolve(
                        cwd,
                        rule
                            .trimEnd()
                            .slice(0, -1)
                            .replaceAll(/\\(?<escaped>[\t #])|\$\$/gv, (_, escaped: string | undefined) => escaped ?? '$'),
                    ),
                ),
            ),
    );
    return units.length === files.length ? files.map((file, index) => [file, entries[index] ?? []] as const) : [];
};

const readManifests = (workspaceRoot: string, manifests: readonly string[]) =>
    Array.match(manifests, {
        onEmpty: () => Effect.succeed(Array.empty<{ readonly file: string; readonly dumped: MetalManifest }>()),
        onNonEmpty: Effect.fnUntraced(function* (files) {
            const cacheRoot = yield* Config.NonEmptyString('CACHE_DIR').pipe(Config.withDefault('.cache'));
            const hashes = yield* Effect.tryPromise({
                try: () =>
                    hashMultiGlobWithWorkspaceContext(
                        workspaceRoot,
                        files.map((file) => [escapeGlob(file), join(escapeGlob(dirname(file)), 'Package@swift-*.swift')]),
                    ),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to hash Swift package manifests for Metal analysis'),
            });
            const dumpCache = NxWorkspace.cache({ workspaceRoot, name: 'rasm-nx-metal-manifests', schema: Schema.String });
            return yield* Effect.forEach(
                Array.zip(files, hashes),
                Effect.fnUntraced(function* ([file, manifestHash]) {
                    const folder = dirname(file);
                    const raw = yield* dumpCache.read(
                        { file },
                        hashObject([manifestHash]),
                        Effect.map(run(['swift', 'package', '--package-path', folder, '--scratch-path', join(cacheRoot, 'swiftpm', folder, '.build'), '--experimental-skip-acquiring-lock', 'dump-package'], { cwd: workspaceRoot }), Struct.get('stdout')),
                    );
                    return { file, dumped: yield* decodeManifest(raw) };
                }),
                { concurrency: 'unbounded' },
            );
        }),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Metal = {
    file: import.meta.filename,
    host: 'metal',
    scope: { env: 'NX_METAL_INPUTS' },
    files: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.fromJsonString),
    version: { runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' },
    variables: ENVIRONMENT,
    environment: COMPILER_OPTIONS.map((env) => ({ env })),
    configuration: Config.all(Record.map(Struct.Record(ENVIRONMENT, Config.String), (string, name) => Config.option(string(name)).pipe(Config.map(Option.getOrUndefined)))),
    readManifests,
    cacheable: (workspace: string, { config, group, environment }: { readonly config: string; readonly group: ShaderGroup; readonly environment: CompilerEnvironment }) => {
        const root = realpathSync(workspace);
        return !mutableSearch(environment) && [config, ...group.includes, ...group.units, ...group.headers].every((file) => under(existsSync(resolve(root, file)) ? realpathSync(resolve(root, file)) : resolve(root, file), root));
    },
    groups: (workspace: string, packages: readonly { readonly file: string; readonly dumped: MetalManifest }[], { probes, includes, headers }: { readonly probes: readonly string[]; readonly includes: readonly string[]; readonly headers: readonly string[] }): readonly ShaderGroup[] => {
        const absolute = (at: string) => resolve(workspace, at);
        const isDirectory = (at: string) => statSync(absolute(at), { throwIfNoEntry: false })?.isDirectory() === true;
        const libraries = packages.flatMap(({ file, dumped }) => {
            const folder = dirname(file);
            const singleRegular = dumped.targets.filter(({ type }) => type === 'regular' || type === 'executable').length === 1;
            const resolved = dumped.targets.map((target) => {
                const special = SPECIAL_DIRS[target.type];
                const candidates: Array.NonEmptyReadonlyArray<string> = special === undefined ? [`Sources/${target.name}`, ...DEFAULT_SOURCE_DIRS.slice(1).map((d) => `${d}/${target.name}`), ...(singleRegular ? DEFAULT_SOURCE_DIRS : [])] : [`${special}/${target.name}`, special];
                const targetDir = join(folder, target.path ?? candidates.find((c) => existsSync(resolve(workspace, folder, c))) ?? candidates[0]);
                const fixedModule = Record.get(SPECIAL_MODULES, target.type);
                const absDir = absolute(targetDir);
                const excluded = target.exclude.map((entry) => join(targetDir, entry));
                const files =
                    Option.isNone(fixedModule) && existsSync(absDir)
                        ? globSync('**/*', { cwd: absDir, withFileTypes: true })
                              .filter((e) => e.isFile() || e.isSymbolicLink())
                              .map((e) => join(targetDir, relative(absDir, join(e.parentPath, e.name))))
                              .filter((f) => !excluded.some((skip) => under(f, skip)))
                        : [];
                const isClang = !files.some((f) => extname(f) === '.swift') && files.some((f) => CLANG_EXTENSIONS.has(extname(f)));
                return { target, targetDir, moduleType: Option.getOrElse(fixedModule, () => (isClang ? ('ClangTarget' as const) : ('SwiftTarget' as const))), metalSources: files.filter((f) => extname(f) === '.metal') };
            });
            const byName = new Map(resolved.map((entry) => [entry.target.name, entry] as const));
            const metalRoot = ({ targetDir }: { readonly targetDir: string }) => join(targetDir, 'Metal');
            const direct = ({ target }: (typeof resolved)[number]) => target.dependencies.flatMap(({ byName: named, target: dep }) => Array.fromNullishOr(named?.[0] ?? dep?.[0]).flatMap((n) => Array.fromNullishOr(byName.get(n))));
            const isNative = ({ moduleType }: (typeof resolved)[number]) => moduleType === 'ClangTarget' || moduleType === 'SystemLibraryTarget';
            const searchPaths = new Map(resolved.filter(({ moduleType }) => moduleType === 'ClangTarget').map(({ target, targetDir }) => [target.name, target.settings.flatMap(({ kind: { headerSearchPath } }) => Array.fromNullishOr(headerSearchPath).map(({ value }) => join(targetDir, value)))] as const));
            const headerRoots = new Map(resolved.filter(isNative).map((e) => [e.target.name, e.moduleType === 'ClangTarget' ? join(e.targetDir, e.target.publicHeadersPath ?? 'include') : e.targetDir] as const));
            return resolved
                .filter(({ target }) => target.pluginUsages?.some(({ plugin }) => plugin?.[0] === 'MetalShaderPlugin') === true)
                .map((entry): ShaderGroup => {
                    const root = metalRoot(entry);
                    const linked = direct(entry)
                        .filter(isNative)
                        .map(({ targetDir }) => targetDir);
                    const units = Array.dedupe([...[root, ...linked].flatMap((at) => (existsSync(absolute(at)) ? globSync('**/*.metal', { cwd: absolute(at) }).map((s) => join(at, s)) : [])), ...entry.metalSources])
                        .filter((at) => existsSync(absolute(at)))
                        .toSorted();
                    const imported = Reach.from([entry], direct, true).filter((dep) => dep.moduleType === 'SwiftTarget' && isDirectory(metalRoot(dep)));
                    const modules = Array.dedupe([entry, ...Reach.from([entry, ...imported].flatMap(direct).filter(isNative), direct)]);
                    const includeRoots = [...entry.metalSources.map(dirname), ...modules.flatMap(({ target: { name } }) => Array.fromNullishOr(headerRoots.get(name))), ...imported.map(metalRoot)];
                    const search = Array.dedupe([
                        ...modules.flatMap(({ target: { name } }) => searchPaths.get(name) ?? []),
                        ...modules.filter(isNative).flatMap(({ targetDir }) => {
                            const dir = absolute(targetDir);
                            const manifest = join(dir, 'CMakeLists.txt');
                            return existsSync(manifest)
                                ? [
                                      ...readFileSync(manifest, 'utf-8')
                                          .replaceAll(/#[^\n\r]*/gv, '')
                                          .matchAll(/\bBASE_DIRS\s+(?<base>"[^"]+"|[^\s\)]+)/gv),
                                  ]
                                      .map(({ groups }) => relative(workspace, resolve(dir, (groups?.['base'] ?? '').replaceAll(/^"|"$/gv, ''))))
                                      .filter(isDirectory)
                                : [];
                        }),
                    ]);
                    const owned = Array.dedupe([root, ...includeRoots]);
                    const headerPatterns = [...owned.map((at) => join(at, '**/*')), ...search.flatMap((at) => (owned.includes(at) ? [] : [join(at, owned.some((child) => under(child, at)) ? '*' : '**/*')]))];
                    return { name: entry.target.name, root: entry.targetDir, units, includes: Array.dedupe([...Array.filter([root], isDirectory), ...includeRoots, ...search]), headers: Array.dedupe(headerPatterns) };
                });
        });
        const assigned = new Set(libraries.flatMap(({ units }) => units));
        const units = Array.dedupe(probes)
            .filter((unit) => !assigned.has(unit))
            .toSorted();
        return [...libraries, ...(units.length === 0 ? [] : [{ units, includes, headers: Array.dedupe([...headers, ...units.map((u) => join(dirname(u), '**/*'))]) }])];
    },
    analyze: Effect.fnUntraced(function* ({ cwd, config, groups, triggers = [], changes, slots }: { readonly cwd: string; readonly config: string; readonly groups: readonly ShaderGroup[]; readonly triggers?: readonly string[]; readonly changes: ReadonlySet<string> | null; readonly slots: number }) {
        const optionFiles = [config, ...triggers, relative(cwd, import.meta.filename)];
        const changed = changes ?? new Set<string>();
        const all = changes === null || optionFiles.some((file) => changed.has(file));
        const chosen = groups.flatMap((group) => {
            const headers = all ? [] : [...changed].filter((file) => extname(file) !== '.md' && group.headers.some((pattern) => file === pattern || matchesGlob(file, pattern)));
            const direct = all ? group.units : group.units.filter((file) => changed.has(file));
            const indirect = headers.length > 0 ? group.units.filter((file) => !changed.has(file)) : [];
            return direct.length + indirect.length > 0 ? [{ group, headers, direct, indirect }] : [];
        });
        const concurrency = Number.clamp(Math.floor(availableParallelism() / slots), { minimum: 1, maximum: availableParallelism() });
        const selected = yield* Effect.forEach(
            chosen,
            Effect.fnUntraced(function* ({ group, headers, direct, indirect }) {
                const compiler = ['xcrun', '--sdk', 'macosx', 'metal', '--config', config, ...group.includes.map((at) => `-I${at}`), '-x', 'metal'] as const;
                const dependencies =
                    indirect.length === 0 || headers.some((at) => !existsSync(resolve(cwd, at)))
                        ? []
                        : yield* run([...compiler, '-MM', '-MP', '-MT', 'shader', ...indirect], { cwd }).pipe(
                              Effect.map(({ stdout }) => parseDependencyRules(cwd, indirect, stdout)),
                              Effect.catchTag('ExitError', () => Effect.succeed([])),
                          );
                const affected = dependencies.length === indirect.length ? dependencies.filter(([, edges]) => edges.some((at) => changed.has(at))).map(([unit]) => unit) : indirect;
                return { compiler, files: [...direct, ...affected] };
            }),
            { concurrency },
        );
        debug(
            'selected %j',
            selected.flatMap(({ files }) => files),
        );
        const width = Math.max(1, Math.ceil(Number.sumAll(selected.map(({ files }) => files.length)) / concurrency));
        const jobs = selected.flatMap(({ compiler, files }) =>
            Map.groupBy(files, (_, i) => Math.floor(i / width))
                .values()
                .map((chunk) => ({ compiler, chunk }))
                .toArray(),
        );
        using compiled = mkdtempDisposableSync(join(tmpdir(), 'metal-'));
        const tasks = jobs.flatMap((job, index) => [{ ...job, code: undefined }, ...job.chunk.map((unit, at) => ({ ...job, chunk: [unit], code: join(compiled.path, `${index}-${at}.ll`) }))]);
        const reports = yield* Effect.forEach(
            tasks,
            ({ compiler, chunk, code }) =>
                run([...compiler, ...(code === undefined ? ['--analyze'] : ['-S', '-emit-llvm', '-gline-tables-only', '-o', code]), ...chunk], { cwd }).pipe(
                    Effect.map(({ stderr }) => {
                        const recursive = UndefinedOr.match(code === undefined ? undefined : readFileSync(code, 'utf-8'), {
                            onUndefined: () => [],
                            onDefined: (air) => {
                                const captured = (pattern: RegExp) => [...air.matchAll(pattern)].map((match) => match.groups ?? {});
                                const sources = new Map(captured(SOURCE).map(({ file, path = '' }) => [file, relative(cwd, resolve(cwd, path))]));
                                const places = new Map(captured(SUBPROGRAM).map(({ scope, file, line }) => [scope, `${sources.get(file)}:${line}`]));
                                const functions = [...air.matchAll(DEFINITION)].map(([body, name, scope]) => ({ name, place: places.get(scope), calls: new Set([...body.matchAll(CALL)].map(([, callee]) => callee)) }));
                                const indices = new Map(functions.map(({ name }, index) => [name, index]));
                                const calls = functions.flatMap((caller, source) => [...caller.calls].flatMap((callee) => Array.fromNullishOr(indices.get(callee)).map((target) => ({ source, target }))));
                                const graph = Graph.fromSnapshot({ type: 'directed', nodes: functions.map((data, index) => ({ index, data })), edges: calls.map((edge, index) => ({ ...edge, data: undefined, index })) });
                                return Graph.stronglyConnectedComponents(graph)
                                    .filter(([first, ...rest]) => first !== undefined && (rest.length > 0 || Graph.hasEdge(graph, first, first)))
                                    .map(
                                        ([first = 0]) =>
                                            `${functions[first]?.place}:1: error: recursion survives compilation and takes GPU stack at each level, past 'maxCallStackDepth' a call returns a wrong value, return a scalar or vector from the fold or pass it a continuation, so that its last call compiles to a loop\n`,
                                    );
                            },
                        });
                        return { diagnostics: [stderr, ...recursive].join(''), passed: recursive.length === 0 };
                    }),
                    Effect.catchTag('ExitError', ({ stderr, message }) => Effect.succeed({ diagnostics: stderr || `${message}\n`, passed: false })),
                ),
            { concurrency },
        );
        const uniqueDiagnostics = new Map(
            reports.flatMap(({ diagnostics }) =>
                diagnostics
                    .split(DIAGNOSTIC_SPLIT)
                    .filter(Boolean)
                    .map((block) => [block.replace(/^(?:In file included from [^\n]*\n)+/v, ''), block] as const),
            ),
        );
        return { diagnostics: [...uniqueDiagnostics.values()].join(''), passed: reports.every(({ passed }) => passed) };
    }),
} as const;

if (import.meta.main) {
    Effect.gen(function* () {
        const {
            values: { config, trigger = [], manifest = [], include = [], header = [], slots: rawSlots },
            positionals,
        } = parseArgs({ allowPositionals: true, options: { config: { type: 'string' }, trigger: { type: 'string', multiple: true }, manifest: { type: 'string', multiple: true }, include: { type: 'string', multiple: true }, header: { type: 'string', multiple: true }, slots: { type: 'string' } } });
        const configPath = yield* Effect.fromNullishOr(config).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: '--config path' }, 'metal')));
        const cwd = process.cwd();
        const [selection = '', related = ''] = (manifest.length > 0 ? yield* Effect.promise(() => text(process.stdin)) : '').split('\0\0');
        const changes =
            manifest.length > 0
                ? new Set(splitNullPaths(cwd, selection))
                : yield* Config.schema(Metal.files, Metal.scope.env).pipe(
                      Config.withDefault(null),
                      Config.map((files) => (files === null ? null : new Set(files))),
                  );
        const eligible = new Set([...splitNullPaths(cwd, selection), ...splitNullPaths(cwd, related)].filter((file) => file.endsWith('.metal') && existsSync(file)));
        const groups: readonly ShaderGroup[] = yield* Array.match(manifest, {
            onEmpty: () => Effect.succeed([{ units: positionals.filter(existsSync), includes: include, headers: header }]),
            onNonEmpty: (manifests) =>
                Array.match([...eligible], {
                    onEmpty: () => Effect.succeed([]),
                    onNonEmpty: (probes) => Effect.promise(() => Runtime(readManifests(cwd, manifests))).pipe(Effect.map((pkgs) => Metal.groups(cwd, pkgs, { probes, includes: include, headers: header }).map((g) => ({ ...g, units: g.units.filter((u) => eligible.has(u)) })))),
                }),
        });
        const slots = Option.fromUndefinedOr(rawSlots).pipe(
            Option.flatMap(decodeSlots),
            Option.getOrElse(() => 1),
        );
        const { diagnostics, passed } = yield* Metal.analyze({ cwd, config: configPath, groups, triggers: [...trigger, ...manifest], changes, slots });
        process.stderr.write(diagnostics);
        process.exitCode = passed ? 0 : 1;
    }).pipe(
        Effect.catchCause((cause) =>
            Effect.sync(() => {
                process.stderr.write(`${Cause.pretty(cause)}\n`);
                process.exitCode = 1;
            }),
        ),
        Effect.runFork,
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metal };
