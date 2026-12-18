import { existsSync, globSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { dirname, extname, join, matchesGlob, relative, resolve, sep } from 'node:path';
import process from 'node:process';
import { debuglog, parseArgs } from 'node:util';
import type { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { Runtime } from '@rasm/nx/runtime';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Effect, Graph, Number, Option, Record, Schema, Struct, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface ShaderGroup {
    readonly name?: string;
    readonly root?: string;
    readonly units: readonly string[];
    readonly includes: readonly string[];
    readonly headers: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const INCLUDE_ENVIRONMENT = ['CPATH', 'CPLUS_INCLUDE_PATH'] as const;
const COMPILER_OPTIONS = ['TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET'] as const;
const ENVIRONMENT = [...INCLUDE_ENVIRONMENT, 'DEVELOPER_DIR', ...COMPILER_OPTIONS] as const;
const DEFINITION = /^define [^@]*@(?<name>"[^"]+"|[\w$.]+)\([^\n]* !dbg (?<scope>!\d+) [\s\S]+?^\}/gmv;
const CALL = /\bcall\b[^\n@]*@(?<name>"[^"]+"|[\w$.]+)\(/gv;
const SUBPROGRAM = /^(?<scope>!\d+) = distinct !DISubprogram\([^\n]*? file: (?<file>!\d+), line: (?<line>\d+)/gmv;
const SOURCE = /^(?<file>!\d+) = !DIFile\(filename: "(?<path>[^"]+)"/gmv;
const DIAGNOSTIC_SPLIT = /(?<!^In file included from [^\n\r\u{2028}\u{2029}]*(?:\r\n|[\n\r\u{2028}\u{2029}]))(?=^(?:In file included from |[^\n\r\u{2028}\u{2029}]+:\d+:\d+: (?:fatal )?(?:error|warning): |\d+ (?:error|warning)s? generated\.$))/mv;
const debug = debuglog('metal');

// --- [MODELS] --------------------------------------------------------------------------

const decodeSlots = Schema.decodeUnknownOption(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const under = (at: string, root: string) => at === root || at.startsWith(`${root}${sep}`);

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
    cacheable: (workspace: string, { config, group, environment }: { readonly config: string; readonly group: ShaderGroup; readonly environment: Record.ReadonlyRecord<(typeof ENVIRONMENT)[number], string | undefined> }) => {
        const root = realpathSync(workspace);
        return !INCLUDE_ENVIRONMENT.some((name) => Boolean(environment[name])) && [config, ...group.includes, ...group.units, ...group.headers].every((file) => under(existsSync(resolve(root, file)) ? realpathSync(resolve(root, file)) : resolve(root, file), root));
    },
    groups: (workspace: string, packages: readonly { readonly file: string; readonly decoded: SwiftPackage }[], { probes, includes, headers }: { readonly probes: readonly string[]; readonly includes: readonly string[]; readonly headers: readonly string[] }): readonly ShaderGroup[] => {
        const absolute = (at: string) => resolve(workspace, at);
        const isDirectory = (at: string) => statSync(absolute(at), { throwIfNoEntry: false })?.isDirectory() === true;
        const libraries = packages.flatMap(({ file, decoded }) => {
            const resolved = decoded.targets.map((target) => {
                const targetDir = join(dirname(file), target.path);
                return { target, targetDir, moduleType: target.moduleType, metalSources: target.sources.filter((at) => extname(at) === '.metal').map((at) => join(targetDir, at)) };
            });
            const byName = new Map(resolved.map((entry) => [entry.target.name, entry] as const));
            const metalRoot = ({ targetDir }: { readonly targetDir: string }) => join(targetDir, 'Metal');
            const direct = ({ target }: (typeof resolved)[number]) => target.targetDependencies.flatMap((name) => Array.fromNullishOr(byName.get(name)));
            const isNative = ({ moduleType }: (typeof resolved)[number]) => moduleType === 'ClangTarget' || moduleType === 'SystemLibraryTarget';
            const searchPaths = new Map(resolved.filter(({ moduleType }) => moduleType === 'ClangTarget').map(({ target, targetDir }) => [target.name, target.settings.flatMap(({ kind: { headerSearchPath } }) => Array.fromNullishOr(headerSearchPath).map(({ value }) => join(targetDir, value)))] as const));
            const headerRoots = new Map(resolved.filter(isNative).map((e) => [e.target.name, e.moduleType === 'ClangTarget' ? join(e.targetDir, e.target.publicHeadersPath ?? 'include') : e.targetDir] as const));
            return resolved
                .filter(({ target }) => target.pluginUsages.some(({ plugin }) => plugin?.[0] === 'MetalShaderPlugin'))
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
                const affected =
                    indirect.length === 0 || headers.some((at) => !existsSync(resolve(cwd, at)))
                        ? indirect
                        : yield* run([...compiler, '-MM', '-MP', '-MT', 'shader', ...indirect], { cwd }).pipe(
                              Effect.map(({ stdout }) => {
                                  const rules = stdout.split(/^shader: /mv).slice(1);
                                  return rules.length === indirect.length
                                      ? indirect.filter((_path, index) =>
                                            (rules[index] ?? '')
                                                .split('\n\n')
                                                .slice(1)
                                                .some((rule) => {
                                                    const header = rule
                                                        .trimEnd()
                                                        .slice(0, -1)
                                                        .replaceAll(/\\(?<escaped>[\t #])|\$\$/gv, (_, escaped: string | undefined) => escaped ?? '$');
                                                    return changed.has(relative(cwd, resolve(cwd, header)));
                                                }),
                                        )
                                      : indirect;
                              }),
                              Effect.catchTag('ExitError', () => Effect.succeed(indirect)),
                          );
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
        const tasks = jobs.flatMap((job) => [{ ...job, lowered: false }, ...job.chunk.map((unit) => ({ ...job, chunk: [unit], lowered: true }))]);
        const reports = yield* Effect.forEach(
            tasks,
            ({ compiler, chunk, lowered }) =>
                run([...compiler, ...(lowered ? ['-S', '-emit-llvm', '-gline-tables-only', '-o', '-'] : ['--analyze']), ...chunk], { cwd }).pipe(
                    Effect.map(({ stdout, stderr }) => {
                        const recursive = UndefinedOr.match(lowered ? stdout : undefined, {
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
            values: { config, trigger = [], include = [], header = [], slots: rawSlots },
            positionals,
        } = parseArgs({ allowPositionals: true, options: { config: { type: 'string' }, trigger: { type: 'string', multiple: true }, include: { type: 'string', multiple: true }, header: { type: 'string', multiple: true }, slots: { type: 'string' } } });
        const configPath = yield* Effect.fromNullishOr(config).pipe(Effect.mapError(NxError.from({ _tag: 'Missing', expected: '--config path' }, 'metal')));
        const changes = yield* Config.schema(Metal.files, Metal.scope.env).pipe(
            Config.withDefault(null),
            Config.map((files) => (files === null ? null : new Set(files))),
        );
        const slots = Option.fromUndefinedOr(rawSlots).pipe(
            Option.flatMap(decodeSlots),
            Option.getOrElse(() => 1),
        );
        const { diagnostics, passed } = yield* Metal.analyze({ cwd: process.cwd(), config: configPath, groups: [{ units: positionals.filter(existsSync), includes: include, headers: header }], triggers: trigger, changes, slots });
        process.stderr.write(diagnostics);
        process.exitCode = passed ? 0 : 1;
    }).pipe(
        Runtime.provide,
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
