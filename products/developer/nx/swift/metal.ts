import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { hash } from 'node:crypto';
import { once } from 'node:events';
import { existsSync, globSync, mkdirSync, mkdtempDisposableSync, readFileSync, realpathSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { availableParallelism, devNull, tmpdir } from 'node:os';
import { basename, dirname, isAbsolute, join, matchesGlob, relative, resolve, sep } from 'node:path';
import process from 'node:process';
import { text } from 'node:stream/consumers';
import { debuglog, parseArgs } from 'node:util';
import { Array, Cause, Config, ConfigProvider, Effect, Graph, Number, Option, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import type { SwiftPackage } from '#/swift-package';

// --- [TYPES] ---------------------------------------------------------------------------

interface CompilerGroup {
    readonly name?: string;
    readonly root?: string;
    readonly units: readonly string[];
    readonly includes: readonly string[];
    readonly headers: readonly string[];
}

type CompilerEnvironment = Record.ReadonlyRecord<(typeof ENVIRONMENT)[number], string | undefined>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const INCLUDE_ENVIRONMENT = ['CPATH', 'CPLUS_INCLUDE_PATH'] as const;
const COMPILER_OPTIONS = ['TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET'] as const;
const SHARED_HOST_VARIABLES = ['CLAUDECODE', 'CODEX_CI', 'ANTIGRAVITY_AGENT'] as const;
const ENVIRONMENT = [...INCLUDE_ENVIRONMENT, 'DEVELOPER_DIR', ...COMPILER_OPTIONS] as const;
const DEFINITION = /^define [^@]*@(?<name>"[^"]+"|[\w$.]+)\([^\n]* !dbg (?<scope>!\d+) [^]*?^\}/gmu;
const CALL = /\bcall\b[^@\n]*@(?<name>"[^"]+"|[\w$.]+)\(/gu;
const SUBPROGRAM = /^(?<scope>!\d+) = distinct !DISubprogram\([^\n]*? file: (?<file>!\d+), line: (?<line>\d+)/gmu;
const SOURCE = /^(?<file>!\d+) = !DIFile\(filename: "(?<path>[^"]+)"/gmu;
const debug = debuglog('metal');
const decodeSlots = Schema.decodeUnknownOption(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)));

// --- [MODELS] --------------------------------------------------------------------------

const Index = Schema.Record(Schema.String, Schema.Struct({ digest: Schema.String, headers: Schema.Array(Schema.String) })).pipe(Schema.fromJsonString);
const decodeIndex = Schema.decodeOption(Index);
const encodeIndex = Schema.encodeEffect(Index);
const encodeInputs = Schema.encodeSync(Schema.String.pipe(Schema.NullOr, Schema.Array, Schema.fromJsonString));
const encodeOverlay = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const mutableSearch = (environment: CompilerEnvironment) => INCLUDE_ENVIRONMENT.some((name) => Boolean(environment[name]));
const ordered = <A>(values: readonly A[]) => [...new Set(values)];
const under = (at: string, root: string) => at === root || at.startsWith(`${root}${sep}`);

const paths = (value: string) =>
    value
        .split('\0')
        .filter(Boolean)
        .map((at) => relative('.', at));

const rules = (files: readonly string[], report: string) => {
    const units = report.split(/^shader: /mu).slice(1);
    const entries = units.map((unit) =>
        unit
            .split('\n\n')
            .slice(1)
            .map((rule) =>
                relative(
                    '.',
                    rule
                        .trimEnd()
                        .slice(0, -1)
                        .replaceAll(/\\(?<escaped>[ #\t])|\$\$/gu, (_, escaped: string | undefined) => escaped ?? '$'),
                ),
            ),
    );
    return units.length === files.length ? files.map((file, index) => [file, entries[index] ?? []] as const) : [];
};

const spawnEnv = () => Record.filter(process.env, (_, name) => name !== 'SDKROOT');

const discover = (files: readonly string[], [tool, ...args]: readonly [string, ...string[]]): (readonly [string, readonly string[] | undefined])[] => {
    const report = spawnSync(tool, [...args, '-MM', '-MG', '-MP', '-MT', 'shader', ...files], { encoding: 'utf-8', env: spawnEnv() });
    assert.ifError(report.error);
    const entries = rules(files, report.stdout);
    const middle = Math.floor(files.length / 2);
    return Option.liftPredicate(entries, (found) => report.status === 0 && found.length === files.length).pipe(Option.getOrElse(() => (middle === 0 ? files.map((file) => [file, undefined] as const) : [files.slice(0, middle), files.slice(middle)].flatMap((part) => discover(part, [tool, ...args])))));
};

const fingerprint = (values: readonly (string | undefined)[]) => hash('sha256', encodeInputs(values.map((value) => value ?? null)));

const Metal = {
    file: import.meta.filename,
    host: 'metal',
    scope: { env: 'NX_METAL_INPUTS' },
    files: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.fromJsonString),
    version: { runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' },
    variables: ENVIRONMENT,
    environment: COMPILER_OPTIONS.map((env) => ({ env })),
    configuration: Config.all(Record.map(Struct.Record(ENVIRONMENT, Config.String), (string, name) => Config.option(string(name)).pipe(Config.map(Option.getOrUndefined)))),
    cacheable: (workspace: string, { config, group, environment }: { readonly config: string; readonly group: CompilerGroup; readonly environment: CompilerEnvironment }) => {
        const root = realpathSync(workspace);
        return (
            !mutableSearch(environment) &&
            [config, ...group.includes, ...group.units, ...group.headers].every((file) => {
                const at = resolve(root, file);
                return under(existsSync(at) ? realpathSync(at) : at, root);
            })
        );
    },
    groups: (workspace: string, packages: readonly { readonly file: string; readonly decoded: SwiftPackage }[], { probes, includes, headers: probeHeaders }: { readonly probes: readonly string[]; readonly includes: readonly string[]; readonly headers: readonly string[] }): readonly CompilerGroup[] => {
        const absolute = (at: string) => resolve(workspace, at);
        const isDirectory = (at: string) => statSync(absolute(at), { throwIfNoEntry: false })?.isDirectory() === true;
        const libraries = packages.flatMap(({ file, decoded: { dumped, described } }) => {
            const folder = dirname(file);
            const declared = new Map(dumped.targets.map((target) => [target.name, target]));
            const targets = new Map(described.targets.map((target) => [target.name, target]));
            const pathOf = ({ path }: { readonly path: string }) => join(folder, path);
            const metalRoot = (target: { readonly path: string }) => join(pathOf(target), 'Metal');
            const direct = ({ target_dependencies }: { readonly target_dependencies: readonly string[] }) => target_dependencies.flatMap((name) => Array.fromNullishOr(targets.get(name)));
            const walk = (start: SwiftPackage['described']['targets'][number]) => {
                const descend = (reached: ReadonlySet<typeof start>, target: typeof start): ReadonlySet<typeof start> => direct(target).reduce((visited, dependency) => (visited.has(dependency) ? visited : descend(visited.union(new Set([dependency])), dependency)), reached);
                return [...descend(new Set([start]), start)].slice(1);
            };
            const clang = described.targets.filter(({ module_type }) => module_type === 'ClangTarget');
            const searchPaths = new Map(clang.map((module) => [module.name, (declared.get(module.name)?.settings ?? []).flatMap(({ kind: { headerSearchPath } }) => Array.fromNullishOr(headerSearchPath).map(({ value }) => join(pathOf(module), value)))]));
            const headerRoots = new Map([...clang.map((target) => [target.name, join(pathOf(target), declared.get(target.name)?.publicHeadersPath ?? 'include')] as const), ...described.targets.filter(({ module_type }) => module_type === 'SystemLibraryTarget').map((target) => [target.name, pathOf(target)] as const)]);
            return described.targets
                .filter((target) => declared.get(target.name)?.pluginUsages?.some(({ plugin }) => plugin?.[0] === 'MetalShaderPlugin') === true)
                .map((target): CompilerGroup => {
                    const root = metalRoot(target);
                    const native = (dependencies: readonly (typeof target)[]) => dependencies.filter(({ module_type }) => module_type === 'ClangTarget' || module_type === 'SystemLibraryTarget');
                    const linked = native(direct(target)).map(pathOf);
                    const sourceFiles = target.sources.map((at) => join(pathOf(target), at)).filter((at) => at.endsWith('.metal'));
                    const units = ordered([...[root, ...linked].flatMap((at) => globSync('**/*.metal', { cwd: absolute(at) }).map((shader) => join(at, shader))), ...sourceFiles])
                        .filter((at) => existsSync(absolute(at)))
                        .toSorted();
                    const imported = walk(target).filter((dependency) => dependency.module_type === 'SwiftTarget' && isDirectory(metalRoot(dependency)));
                    const reached = native([target, ...imported].flatMap(direct));
                    const modules = ordered([target, ...reached, ...reached.flatMap(walk)]);
                    const publicRoots = modules.flatMap((dependency) => Array.fromNullishOr(headerRoots.get(dependency.name)));
                    const includeRoots = [...sourceFiles.map(dirname), ...publicRoots, ...imported.map(metalRoot)];
                    const search = ordered([
                        ...modules.flatMap(({ name }) => searchPaths.get(name) ?? []),
                        ...native(modules).flatMap((dependency) => {
                            const dir = absolute(pathOf(dependency));
                            const manifest = join(dir, 'CMakeLists.txt');
                            return existsSync(manifest)
                                ? readFileSync(manifest, 'utf-8')
                                      .matchAll(/\bBASE_DIRS\s+(?<base>[^\s)]+)/gu)
                                      .map(({ groups }) => relative(workspace, resolve(dir, (groups?.['base'] ?? '').replaceAll(/^"|"$/gu, ''))))
                                      .filter(isDirectory)
                                      .toArray()
                                : [];
                        }),
                    ]);
                    const owned = ordered([root, ...includeRoots]);
                    const headers = [...owned.map((at) => join(at, '**/*')), ...search.flatMap((at) => (owned.includes(at) ? [] : [join(at, owned.some((child) => under(child, at)) ? '*' : '**/*')]))];
                    return { name: target.name, root: pathOf(target), units, includes: ordered([...Array.filter([root], isDirectory), ...includeRoots, ...search]), headers: ordered(headers) };
                });
        });
        const assigned = new Set(libraries.flatMap(({ units }) => units));
        const units = ordered(probes)
            .filter((unit) => !assigned.has(unit))
            .toSorted();
        const headers = ordered([...probeHeaders, ...units.map((unit) => join(dirname(unit), '**/*'))]);
        return [...libraries, ...(units.length === 0 ? [] : [{ units, includes, headers }])];
    },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    Effect.gen(function* () {
        const {
            values: { config, trigger = [], manifest = [], include = [], header = [], slots: rawSlots },
            positionals,
        } = parseArgs({
            allowPositionals: true,
            options: {
                config: { type: 'string' },
                trigger: { type: 'string', multiple: true },
                manifest: { type: 'string', multiple: true },
                include: { type: 'string', multiple: true },
                header: { type: 'string', multiple: true },
                slots: { type: 'string' },
            },
        });
        assert.ok(config !== undefined);
        const root = process.cwd();
        const standardInput = manifest.length > 0 ? yield* Effect.promise(() => text(process.stdin)) : '';
        const [selection = '', related = ''] = standardInput.split('\0\0');
        const [environment, cacheDirectory, nxTaskProject, ...sharedHosts] = yield* Config.all([
            Metal.configuration,
            Config.option(Config.String('CACHE_DIR')).pipe(Config.map(Option.getOrUndefined)),
            Config.option(Config.String('NX_TASK_TARGET_PROJECT')),
            ...SHARED_HOST_VARIABLES.map((name) => Config.option(Config.NonEmptyString(name))),
        ]).parse(ConfigProvider.fromEnv({ preserveEmptyStrings: true }));
        const changes =
            manifest.length > 0
                ? new Set(paths(selection))
                : yield* Config.schema(Metal.files, Metal.scope.env).pipe(
                      Config.withDefault(null),
                      Config.map((files) => (files === null ? null : new Set(files))),
                  );
        const eligible = new Set([...paths(selection), ...paths(related)].filter((file) => file.endsWith('.metal') && existsSync(file)));
        const catalog: readonly CompilerGroup[] = yield* Array.match(manifest, {
            onEmpty: () => Effect.succeed([{ units: positionals.filter(existsSync), includes: include, headers: header }]),
            onNonEmpty: (manifests) =>
                Array.match([...eligible], {
                    onEmpty: () => Effect.succeed([]),
                    onNonEmpty: Effect.fnUntraced(function* (probes) {
                        const [{ Runtime }, { SwiftPackage }] = yield* Effect.promise(() => Promise.all([import('@rasm/nx/runtime'), import('#/swift-package')]));
                        const readPackages = Effect.gen(function* () {
                            const reader = yield* SwiftPackage.open(root, manifests);
                            const decoded = yield* Effect.forEach(manifests, reader.read);
                            return Array.zip(manifests, decoded).map(([file, { decoded: report }]) => ({ file, decoded: report }));
                        });
                        const packages = yield* Effect.promise(() => Runtime(readPackages));
                        return Metal.groups(root, packages, { probes, includes: include, headers: header }).map((group) => ({ ...group, units: group.units.filter((unit) => eligible.has(unit)) }));
                    }),
                }),
        });
        const options = [config, ...trigger, ...manifest, relative('.', Metal.file)];
        const changed = changes ?? new Set<string>();
        const all = changes === null || options.some((file) => changed.has(file));
        const chosen = catalog.flatMap((group) => {
            const headers = all ? [] : [...changed].filter((file) => group.headers.some((pattern) => file === pattern || matchesGlob(file, pattern)));
            const direct = all ? group.units : group.units.filter((file) => changed.has(file));
            const indirect = headers.length > 0 ? group.units.filter((file) => !changed.has(file)) : [];
            return direct.length + indirect.length > 0 ? [{ group, headers, direct, indirect }] : [];
        });
        const childEnv = spawnEnv();
        const xcrun = (args: readonly string[]) => Effect.promise(() => text(spawn('xcrun', ['--sdk', 'macosx', ...args], { env: childEnv, stdio: ['ignore', 'pipe', 'inherit'] }).stdout));
        const toolchain = chosen.length === 0 || (cacheDirectory ?? '') === '' ? [] : yield* Effect.all([xcrun(['metal', '--version']).pipe(Effect.map((version) => version.slice(0, Option.getOrUndefined(String.indexOf(version, '\n'))))), xcrun(['--show-sdk-build-version'])], { concurrency: 'unbounded' });
        const selected = chosen.map(({ group, headers, direct, indirect }) => {
            const args = ['xcrun', '--sdk', 'macosx', 'metal', '--config', config, ...group.includes.map((at) => `-I${at}`), '-x', 'metal'] as const;
            const cache = Option.fromUndefinedOr(cacheDirectory).pipe(
                Option.filter((directory) => directory !== '' && group.units.length > 0 && !mutableSearch(environment) && !group.headers.some(isAbsolute)),
                Option.map((directory) => {
                    const inputs = globSync([...group.headers], { withFileTypes: true })
                        .filter((entry) => entry.isFile() || entry.isSymbolicLink())
                        .map((entry) => join(entry.parentPath, entry.name))
                        .toSorted();
                    const hashes = new Map<string, string | undefined>();
                    const contents = (at: string) => hashes.getOrInsertComputed(at, (file) => (existsSync(file) ? hash('sha256', readFileSync(file)) : undefined));
                    const context = fingerprint([process.cwd(), ...ENVIRONMENT.map((name) => environment[name]), ...inputs, contents(Metal.file), ...toolchain]);
                    const path = join(directory, 'metal', fingerprint(args));
                    const cached = (existsSync(path) ? Option.getOrUndefined(decodeIndex(readFileSync(path, 'utf-8'))) : undefined) ?? {};
                    const digest = (unit: string, entries: readonly string[]) => fingerprint([context, contents(unit), ...options.map(contents), ...entries.flatMap((at) => [at, contents(at)])]);
                    return {
                        previous: (unit: string) => cached[unit]?.headers,
                        lookup: (unit: string) => {
                            const entry = cached[unit];
                            return entry !== undefined && entry.digest === digest(unit, entry.headers) ? entry.headers : undefined;
                        },
                        save: (updates: readonly (readonly [string, readonly string[]])[]) => {
                            const index = Record.fromEntries(updates.map(([file, edges]) => [file, { digest: digest(file, edges), headers: edges }] as const));
                            const staging = `${path}.${process.pid}`;
                            return Record.toEntries(index).some(([file, entry]) => cached[file]?.digest !== entry.digest)
                                ? encodeIndex({ ...Record.filter(cached, (_, file) => existsSync(file)), ...index }).pipe(
                                      Effect.flatMap((encoded) =>
                                          Effect.sync(() => {
                                              mkdirSync(dirname(path), { recursive: true });
                                              writeFileSync(staging, encoded);
                                              renameSync(staging, path);
                                          }),
                                      ),
                                  )
                                : Effect.void;
                        },
                    };
                }),
                Option.getOrUndefined,
            );
            const removed = headers.filter((at) => !existsSync(at));
            using folder = removed.length === 0 ? undefined : mkdtempDisposableSync(join(tmpdir(), 'metal-'));
            const overlay = UndefinedOr.map(folder, ({ path }) => {
                const file = join(path, 'includes.json');
                writeFileSync(file, encodeOverlay({ version: 0, 'use-external-names': false, roots: removed.map((at) => ({ type: 'file', name: resolve(at), 'external-contents': devNull })) }));
                return file;
            });
            const known = new Map(indirect.map((file) => [file, overlay === undefined ? cache?.lookup(file) : undefined] as const));
            const dirty = indirect.filter((file) => known.get(file) === undefined);
            debug('discover %j', dirty);
            const scanned = dirty.length === 0 ? [] : discover(dirty, [...args, ...(overlay === undefined ? [] : ['-ivfsoverlay', overlay])]);
            const edges = new Map([...known, ...scanned]);
            const changedNames = new Set(headers.map((at) => basename(at)));
            const affected = indirect.filter((file) => edges.get(file)?.some((at) => changed.has(at)) ?? cache?.previous(file)?.some((at) => changedNames.has(basename(at))) ?? true);
            const discovered = overlay === undefined ? scanned.flatMap(([file, includes]) => Array.fromNullishOr(includes).map((found) => [file, found] as const)) : [];
            return { compiler: args, files: [...direct, ...affected], cache, discovered };
        });
        debug(
            'selected %j',
            selected.flatMap(({ files }) => files),
        );
        const slots = Option.fromUndefinedOr(rawSlots).pipe(
            Option.flatMap(decodeSlots),
            Option.getOrElse(() => (Option.isSome(nxTaskProject) || sharedHosts.some(Option.isSome) ? 2 : 1)),
        );
        const concurrency = Number.clamp(Math.floor(availableParallelism() / slots), { minimum: 1, maximum: availableParallelism() });
        const width = Math.max(1, Math.ceil(Number.sumAll(selected.map(({ files }) => files.length)) / concurrency));
        const jobs = selected.flatMap(({ compiler, files, cache }, group) =>
            Map.groupBy(files, (_, index) => Math.floor(index / width))
                .values()
                .map((chunk) => ({ compiler, chunk, group, track: cache !== undefined }))
                .toArray(),
        );
        using compiled = mkdtempDisposableSync(join(tmpdir(), 'metal-'));
        const tasks = jobs.flatMap((job, index) => [{ ...job, code: undefined }, ...job.chunk.map((unit, at) => ({ ...job, chunk: [unit], code: join(compiled.path, `${index}-${at}.ll`) }))]);
        const reports = yield* Effect.forEach(
            tasks,
            ({ compiler: [tool, ...args], chunk, group, track, code }) =>
                Effect.promise(() => {
                    const deps = track && code !== undefined;
                    const child = spawn(tool, [...args, ...(code === undefined ? ['--analyze'] : ['-S', '-emit-llvm', '-gline-tables-only', '-o', code]), ...(deps ? ['-MMD', '-MP', '-MT', 'shader', '-MF', '-'] : []), ...chunk], { env: childEnv, stdio: ['ignore', 'pipe', 'pipe'] });
                    return Promise.all([once(child, 'close'), text(child.stdout), text(child.stderr)]).then(([, output, diagnostics]) => {
                        const air = code !== undefined && child.exitCode === 0 ? readFileSync(code, 'utf-8') : '';
                        const captured = (pattern: RegExp) => [...air.matchAll(pattern)].map(({ groups = {} }) => groups);
                        const sources = new Map(captured(SOURCE).map(({ file, path = '' }) => [file, relative('.', path)]));
                        const places = new Map(captured(SUBPROGRAM).map(({ scope, file, line }) => [scope, `${sources.get(file)}:${line}`]));
                        const functions = [...air.matchAll(DEFINITION)].map(([body, name, scope]) => ({ name, place: places.get(scope), calls: new Set([...body.matchAll(CALL)].map(([, callee]) => callee)) }));
                        const indices = new Map(functions.map(({ name }, index) => [name, index]));
                        const calls = functions.flatMap((caller, source) => [...caller.calls].flatMap((callee) => Array.fromNullishOr(indices.get(callee)).map((target) => ({ source, target }))));
                        const graph = Graph.fromSnapshot({ type: 'directed', nodes: functions.map((data, index) => ({ index, data })), edges: calls.map((edge, index) => ({ ...edge, data: undefined, index })) });
                        const recursive = Graph.stronglyConnectedComponents(graph)
                            .filter(([first, ...rest]) => first !== undefined && (rest.length > 0 || Graph.hasEdge(graph, first, first)))
                            .map(
                                ([first = 0]) => `${functions[first]?.place}:1: error: recursion survives compilation and takes GPU stack at each level, past 'maxCallStackDepth' a call returns a wrong value, return a scalar or vector from the fold or pass it a continuation, so that its last call compiles to a loop\n`,
                            );
                        return { group, diagnostics: [diagnostics, ...recursive].join(''), passed: child.exitCode === 0 && recursive.length === 0, edges: deps && child.exitCode === 0 ? rules(chunk, output) : [] };
                    });
                }),
            { concurrency },
        );
        yield* Effect.forEach(selected, ({ cache, discovered }, group) => cache?.save([...discovered, ...reports.flatMap((report) => (report.group === group ? report.edges : []))]) ?? Effect.void, { discard: true });
        const uniqueDiagnostics = new Map(
            reports.flatMap(({ diagnostics }) =>
                diagnostics
                    .split(/(?<!^In file included from [^\r\n\u2028\u2029]*(?:\r\n|[\r\n\u2028\u2029]))(?=^(?:In file included from |[^\r\n\u2028\u2029]+:\d+:\d+: (?:fatal )?(?:error|warning): |\d+ (?:error|warning)s? generated\.$))/mu)
                    .filter(Boolean)
                    .map((block) => [block.replace(/^(?:In file included from [^\n]*\n)+/u, ''), block] as const),
            ),
        );
        process.stderr.write([...uniqueDiagnostics.values()].join(''));
        process.exitCode = reports.every(({ passed }) => passed) ? 0 : 1;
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
