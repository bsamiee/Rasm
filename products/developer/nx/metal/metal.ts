import { existsSync, globSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { availableParallelism } from 'node:os';
import { dirname, extname, join, relative, resolve, sep } from 'node:path';
import { debuglog } from 'node:util';
import { quoteShellArg } from '@nx/devkit/internal';
import type { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { Reach } from '@rasm/nx/reach';
import { run } from '@rasm/process/child/run';
import { Array, Config, Effect, Graph, Option, Predicate, Record, Struct, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

interface ShaderGroup {
    readonly name?: string;
    readonly root?: string;
    readonly units: Array.NonEmptyReadonlyArray<string>;
    readonly includes: readonly string[];
    readonly pkgConfig: readonly string[];
    readonly manifests: readonly string[];
    readonly headers: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const INCLUDE_ENVIRONMENT = ['CPATH', 'CPLUS_INCLUDE_PATH'] as const;
const COMPILER_OPTIONS = ['TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET'] as const;
const ENVIRONMENT = [...INCLUDE_ENVIRONMENT, 'DEVELOPER_DIR', ...COMPILER_OPTIONS] as const;
const SEARCH_FLAGS = ['-I', '-isystem', '-F'] as const;
const DEFINITION = /^define [^@]*@(?<name>"[^"]+"|[\w$.]+)\([^\n]* !dbg (?<scope>!\d+) [\s\S]+?^\}/gmv;
const CALL = /\bcall\b[^\n@]*@(?<name>"[^"]+"|[\w$.]+)\(/gv;
const SUBPROGRAM = /^(?<scope>!\d+) = distinct !DISubprogram\([^\n]*? file: (?<file>!\d+), line: (?<line>\d+)/gmv;
const SOURCE = /^(?<file>!\d+) = !DIFile\(filename: "(?<path>[^"]+)"/gmv;
const DIAGNOSTIC_SPLIT = /(?<!^In file included from [^\n\r\u{2028}\u{2029}]*(?:\r\n|[\n\r\u{2028}\u{2029}]))(?=^(?:In file included from |[^\n\r\u{2028}\u{2029}]+:\d+:\d+: (?:fatal )?(?:error|warning): |\d+ (?:error|warning)s? generated\.$))/mv;
const debug = debuglog('metal');

// --- [OPERATIONS] ----------------------------------------------------------------------

const under = (at: string, root: string) => at === root || at.startsWith(`${root}${sep}`);
const packageNames = (groups: readonly Pick<ShaderGroup, 'pkgConfig'>[]) => Array.dedupe(groups.flatMap(Struct.get('pkgConfig')));
const packageCommand = (name: string, option: '--cflags' | '--modversion') => ['pkg-config', option, name] as const;
const searchOptions = Effect.fnUntraced(function* (cwd: string, name: string) {
    const { stdout } = yield* run(packageCommand(name, '--cflags'), { cwd });
    const flags = (yield* Effect.fromResult(CommandLine.template(Object.assign([stdout], { raw: [stdout] })))).filter(Predicate.isString);
    return flags.flatMap((flag, index) => {
        const prefix = SEARCH_FLAGS.find((option) => flag.startsWith(option));
        return prefix === undefined ? [] : Array.fromNullishOr(flag === prefix ? flags[index + 1] : flag.slice(prefix.length)).map((path) => `${prefix === '-F' ? prefix : '-isystem'}${path}`);
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Metal = {
    variables: ENVIRONMENT,
    inputs: (groups: readonly ShaderGroup[]) => [
        { runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' },
        ...COMPILER_OPTIONS.map((env) => ({ env })),
        ...packageNames(groups).map((name) => ({ runtime: [packageCommand(name, '--modversion'), packageCommand(name, '--cflags')].map((command) => command.map(quoteShellArg).join(' ')).join(' && ') })),
    ],
    configuration: Config.all(Record.map(Struct.Record(ENVIRONMENT, Config.String), (string, name) => Config.option(string(name)).pipe(Config.map(Option.getOrUndefined)))),
    cacheable: (workspace: string, { config, group, environment }: { readonly config: string; readonly group: ShaderGroup; readonly environment: Record.ReadonlyRecord<(typeof ENVIRONMENT)[number], string | undefined> }) => {
        const root = realpathSync(workspace);
        return !INCLUDE_ENVIRONMENT.some((name) => Boolean(environment[name])) && [config, ...group.manifests, ...group.includes, ...group.units, ...group.headers].every((file) => under(existsSync(resolve(root, file)) ? realpathSync(resolve(root, file)) : resolve(root, file), root));
    },
    groups: (workspace: string, packages: readonly { readonly file: string; readonly decoded: SwiftPackage }[], { probes, includes, headers }: { readonly probes: readonly string[]; readonly includes: readonly string[]; readonly headers: readonly string[] }): readonly ShaderGroup[] => {
        const absolute = (at: string) => resolve(workspace, at);
        const isDirectory = (at: string) => statSync(absolute(at), { throwIfNoEntry: false })?.isDirectory() === true;
        const byRoot = new Map(
            packages.map(({ file, decoded }) => {
                const folder = dirname(file);
                const targets = new Map(
                    decoded.targets.map((target) => {
                        const dir = join(folder, target.path);
                        return [target.name, { ...target, file, dir, metal: join(dir, 'Metal') }] as const;
                    }),
                );
                const named = (names: readonly string[]) => names.flatMap((name) => Array.fromNullishOr(targets.get(name)));
                const products = new Map(decoded.products.map((product) => [product.name, named(product.targets)] as const));
                return [absolute(folder), { targets, named, products, locals: decoded.localDependencies }] as const;
            }),
        );
        const dependencies = new Map(
            byRoot.values().flatMap(({ targets, named, locals }) => {
                const imports = locals.flatMap(({ key, path }) => Array.fromNullishOr(byRoot.get(path)).map(({ products }) => ({ key, products })));
                return targets.values().map((target) => {
                    const linked = target.productDependencies.flatMap(({ used, owner }) => imports.flatMap(({ key, products }) => (owner === null || owner.toLowerCase() === key ? (products.get(used) ?? []) : [])));
                    return [target, [...named(target.targetDependencies), ...linked]] as const;
                });
            }),
        );
        const targets = [...dependencies.keys()];
        const direct = (target: (typeof targets)[number]) => dependencies.get(target) ?? [];
        const isNative = ({ moduleType }: (typeof targets)[number]) => moduleType === 'ClangTarget' || moduleType === 'SystemLibraryTarget';
        const libraries = targets
            .filter(({ pluginUsages }) => pluginUsages.some(({ plugin }) => plugin?.[0] === 'MetalShaderPlugin'))
            .flatMap((entry): ShaderGroup[] => {
                const reachable = Reach.from([entry], direct);
                const imported = reachable.filter((dep) => dep !== entry && dep.moduleType === 'SwiftTarget' && isDirectory(dep.metal));
                const linked = direct(entry).filter(isNative);
                const native = Array.dedupe([entry, ...Reach.from([...linked, ...imported.flatMap(direct).filter(isNative)], direct)]).filter(isNative);
                const declared = entry.sources.filter((at) => extname(at) === '.metal').map((at) => join(entry.dir, at));
                const roots = [entry.metal, ...linked.map(Struct.get('dir'))].filter(isDirectory);
                const units = Array.dedupe([...roots.flatMap((at) => globSync('**/*.metal', { cwd: absolute(at) }).map((s) => join(at, s))), ...declared.filter((at) => existsSync(absolute(at)))]).toSorted();
                const headerRoots = [...declared.map(dirname), ...native.map(({ moduleType, dir, publicHeadersPath }) => (moduleType === 'ClangTarget' ? join(dir, publicHeadersPath ?? 'include') : dir)), ...imported.map(Struct.get('metal'))];
                const clang = native.filter(({ moduleType }) => moduleType === 'ClangTarget').flatMap(({ settings, dir }) => settings.flatMap(({ kind: { headerSearchPath } }) => Array.fromNullishOr(headerSearchPath).map(({ value }) => join(dir, value))));
                const cmake = native.map(({ dir }) => join(dir, 'CMakeLists.txt')).filter((at) => existsSync(absolute(at)));
                const bases = cmake.flatMap((file) =>
                    [
                        ...readFileSync(absolute(file), 'utf-8')
                            .replaceAll(/#[^\n\r]*/gv, '')
                            .matchAll(/\bBASE_DIRS\s+(?<base>"[^"]+"|[^\s\)]+)/gv),
                    ]
                        .map(({ groups }) => relative(workspace, resolve(absolute(dirname(file)), (groups?.['base'] ?? '').replaceAll(/^"|"$/gv, ''))))
                        .filter(isDirectory),
                );
                const search = Array.dedupe([...clang, ...bases]);
                const owned = Array.dedupe([entry.metal, ...headerRoots]);
                const patterns = [...owned.map((at) => join(at, '**/*')), ...search.flatMap((at) => (owned.includes(at) ? [] : [join(at, owned.some((child) => under(child, at)) ? '*' : '**/*')]))];
                return Array.isArrayNonEmpty(units)
                    ? [
                          {
                              name: entry.name,
                              root: entry.dir,
                              units,
                              includes: Array.dedupe([...Array.filter([entry.metal], isDirectory), ...headerRoots, ...search]),
                              pkgConfig: Array.dedupe(reachable.flatMap(Struct.get('pkgConfig'))),
                              manifests: Array.dedupe([...reachable.map(Struct.get('file')), ...cmake]),
                              headers: Array.dedupe(patterns),
                          },
                      ]
                    : [];
            });
        const assigned = new Set(libraries.flatMap(Struct.get('units')));
        const units = Array.dedupe(probes)
            .filter((unit) => !assigned.has(unit))
            .toSorted();
        return Array.isArrayNonEmpty(units) ? [...libraries, { units, includes, pkgConfig: [], manifests: [], headers: Array.dedupe([...headers, ...units.map((u) => join(dirname(u), '**/*'))]) }] : libraries;
    },
    analyze: Effect.fnUntraced(function* ({ cwd, config, groups }: { readonly cwd: string; readonly config: string; readonly groups: readonly Pick<ShaderGroup, 'units' | 'includes' | 'pkgConfig'>[] }) {
        const concurrency = availableParallelism();
        const paths = new Map(yield* Effect.forEach(packageNames(groups), (name) => Effect.map(searchOptions(cwd, name), (options) => [name, options] as const), { concurrency }));
        const selected = groups.flatMap(Struct.get('units'));
        debug('selected %j', selected);
        const width = Math.ceil(selected.length / concurrency);
        const tasks = groups.flatMap(({ units, includes, pkgConfig }) => {
            const search = Array.dedupe([...includes.map((at) => `-I${at}`), ...pkgConfig.flatMap((name) => paths.get(name) ?? [])]);
            const compiler = ['xcrun', '--sdk', 'macosx', 'metal', '--config', config, ...search, '-x', 'metal'] as const;
            return Array.chunksOf(units, width).flatMap((chunk) => [{ compiler, chunk, lowered: false }, ...chunk.map((unit) => ({ compiler, chunk: [unit], lowered: true }))]);
        });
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
                                    .map(([first = 0]) => `${functions[first]?.place}:1: error: recursion survives compilation of ${chunk[0]} and can exceed maxCallStackDepth. Return a scalar or vector from the fold or move the final transformation into its terminal branch.\n`);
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metal };
