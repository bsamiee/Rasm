import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { hash } from 'node:crypto';
import { once } from 'node:events';
import { existsSync, globSync, mkdirSync, mkdtempDisposableSync, readFileSync, realpathSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { availableParallelism, devNull, tmpdir } from 'node:os';
import { basename, dirname, isAbsolute, join, matchesGlob, relative, resolve, sep } from 'node:path';
import process from 'node:process';
import { text } from 'node:stream/consumers';
import { debuglog, parseArgs } from 'node:util';
import { Array, Cause, Config, ConfigProvider, Effect, Number, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import type { SwiftPackage } from '#/swift-package';

// --- [TYPES] ---------------------------------------------------------------------------

interface CompilerGroup {
    readonly name?: string;
    readonly root?: string;
    readonly units: readonly string[];
    readonly includes: readonly string[];
    readonly headers: readonly string[];
    readonly inputs: readonly string[];
    readonly response?: string;
}

type CompilerEnvironment = Record.ReadonlyRecord<(typeof ENVIRONMENT)[number], string | undefined>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const RESPONSE = 'metal.rsp';
const INCLUDE_ENVIRONMENT = ['CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT'] as const;
const ENVIRONMENT = [...INCLUDE_ENVIRONMENT, 'DEVELOPER_DIR', 'TOOLCHAINS', 'XCODE_XCCONFIG_FILE'] as const;
const INCLUDE = /^\s*#include\??\s+"(?<path>[^"]+)"/u;
const DEPLOYMENT = /^\s*MACOSX_DEPLOYMENT_TARGET\s*=\s*(?<version>\d+(?:\.\d+)*)(?=\s|$)/u;
const debug = debuglog('metal');

// --- [MODELS] --------------------------------------------------------------------------

const Index = Schema.Record(Schema.String, Schema.Struct({ digest: Schema.String, headers: Schema.Array(Schema.String) })).pipe(Schema.fromJsonString);
const encodeInputs = Schema.encodeSync(Schema.String.pipe(Schema.NullOr, Schema.Array, Schema.fromJsonString));
const encodeOverlay = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const mutableSearch = (environment: CompilerEnvironment) => INCLUDE_ENVIRONMENT.some((name) => Boolean(environment[name]));
const ordered = <A>(values: readonly A[]) => [...new Set(values)];
const under = (at: string, root: string) => at === root || at.startsWith(`${root}${sep}`);
const lines = (at: string) =>
    existsSync(at)
        ? readFileSync(at, 'utf-8')
              .split(/\r\n?|\n/u)
              .filter(Boolean)
        : [];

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

const discover = (files: readonly string[], [tool, ...args]: readonly [string, ...string[]]): (readonly [string, readonly string[] | undefined])[] => {
    const report = spawnSync(tool, [...args, '-MM', '-MG', '-MP', '-MT', 'shader', ...files], { encoding: 'utf-8' });
    assert.ifError(report.error);
    const entries = rules(files, report.stdout);
    const middle = Math.floor(files.length / 2);
    return Option.liftPredicate(entries, (found) => report.status === 0 && found.length === files.length).pipe(Option.getOrElse(() => (middle === 0 ? files.map((file) => [file, undefined] as const) : [files.slice(0, middle), files.slice(middle)].flatMap((part) => discover(part, [tool, ...args])))));
};

const fingerprint = (values: readonly (string | undefined)[]) => hash('sha256', encodeInputs(values.map((value) => value ?? null)));

const shadow = (removed: readonly string[]) => {
    using stack = new DisposableStack();
    const folder = stack.use(mkdtempDisposableSync(join(tmpdir(), 'metal-')));
    const path = join(folder.path, 'includes.json');
    writeFileSync(path, encodeOverlay({ version: 0, 'use-external-names': false, roots: removed.map((at) => ({ type: 'file', name: resolve(at), 'external-contents': devNull })) }));
    return Object.assign(stack.move(), { path });
};

const settings = (workspace: string, config: string, environment: CompilerEnvironment) => {
    const read = (file: string, parents: ReadonlySet<string> = new Set()): readonly (readonly [file: string, version: string | undefined])[] =>
        parents.has(file)
            ? []
            : [
                  [file, undefined],
                  ...lines(resolve(workspace, file)).flatMap((line) =>
                      UndefinedOr.match(INCLUDE.exec(line)?.groups?.['path'], {
                          onDefined: (quoted) => read(relative(workspace, resolve(workspace, dirname(file), quoted)), new Set([...parents, file])),
                          onUndefined: () => Array.fromNullishOr(DEPLOYMENT.exec(line)?.groups?.['version']).map((version) => [file, version] as const),
                      }),
                  ),
              ];
    const override = environment.XCODE_XCCONFIG_FILE;
    const fallback = read(relative(workspace, resolve(workspace, dirname(config), 'xcode.xcconfig')));
    const chosen = override === undefined || override === '' ? [] : read(relative(workspace, resolve(workspace, override)));
    const last = (entries: typeof fallback) => entries.findLast(([, version]) => version !== undefined)?.[1];
    return { files: ordered([...fallback, ...chosen].map(([file]) => file)), version: last(chosen) ?? last(fallback) };
};

const select = (group: CompilerGroup, { changes, config, triggers, environment }: { readonly changes: ReadonlySet<string> | null; readonly config: string; readonly triggers: readonly string[]; readonly environment: CompilerEnvironment }) => {
    const effective = settings(process.cwd(), config, environment);
    const options = [config, ...group.inputs, ...effective.files, ...triggers];
    const changed = changes ?? new Set<string>();
    const all = changes === null || options.some((file) => changed.has(file));
    const headers = all ? [] : [...changed].filter((file) => !file.endsWith('.metal') && basename(file) !== RESPONSE && group.headers.some((pattern) => file === pattern || matchesGlob(file, pattern)));
    const direct = group.units.filter((file) => all || changed.has(file));
    const indirect = headers.length > 0 ? group.units.filter((file) => !changed.has(file)) : [];
    return { group, version: effective.version, options, changed, headers, direct, indirect };
};

const plan = (
    { group, version: stated, options, changed, headers, direct, indirect }: ReturnType<typeof select>,
    { config, deployment, environment, cacheDirectory }: { readonly config: string; readonly deployment: string | undefined; readonly environment: CompilerEnvironment; readonly cacheDirectory: string | undefined },
) => {
    const version = stated ?? deployment;
    const args = ['xcrun', '--sdk', 'macosx', 'metal', ...Array.fromNullishOr(version).map((minimum) => `-mmacosx-version-min=${minimum}`), '--config', config, ...Array.fromNullishOr(group.response).map((at) => `@${at}`), ...group.includes.map((at) => `-I${at}`), '-x', 'metal'] as const;
    const cache = Option.fromUndefinedOr(cacheDirectory).pipe(
        Option.filter((directory) => directory !== '' && group.units.length > 0 && !mutableSearch(environment) && !group.headers.some(isAbsolute)),
        Option.map((directory) => {
            const inputs = globSync([...group.headers], { withFileTypes: true })
                .filter((entry) => (entry.isFile() || entry.isSymbolicLink()) && !entry.name.endsWith('.metal') && entry.name !== RESPONSE)
                .map((entry) => join(entry.parentPath, entry.name))
                .toSorted();
            const hashes = new Map<string, string | undefined>();
            const contents = (at: string) => hashes.getOrInsertComputed(at, (file) => (existsSync(file) ? hash('sha256', readFileSync(file)) : undefined));
            const context = fingerprint([
                process.cwd(),
                ...ENVIRONMENT.map((name) => environment[name]),
                ...inputs,
                contents(Metal.file),
                execFileSync('xcrun', ['--sdk', 'macosx', 'metal', '--version'], { encoding: 'utf-8' }).split('\n')[0],
                execFileSync('xcrun', ['--sdk', 'macosx', '--show-sdk-build-version'], { encoding: 'utf-8' }),
            ]);
            const path = join(directory, 'metal', fingerprint(args));
            const cached = (existsSync(path) ? Option.getOrUndefined(Schema.decodeOption(Index)(readFileSync(path, 'utf-8'))) : undefined) ?? {};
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
                        ? Schema.encodeEffect(Index)({ ...Record.filter(cached, (_, file) => existsSync(file)), ...index }).pipe(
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
    using overlay = removed.length === 0 ? undefined : shadow(removed);
    const known = new Map(indirect.map((file) => [file, overlay === undefined ? cache?.lookup(file) : undefined] as const));
    const dirty = indirect.filter((file) => known.get(file) === undefined);
    debug('discover %j', dirty);
    const scanned = dirty.length === 0 ? [] : discover(dirty, [...args, ...(overlay === undefined ? [] : ['-ivfsoverlay', overlay.path])]);
    const edges = new Map([...known, ...scanned]);
    const changedNames = new Set(headers.map((at) => basename(at)));
    const affected = indirect.filter((file) => edges.get(file)?.some((at) => changed.has(at)) ?? cache?.previous(file)?.some((at) => changedNames.has(basename(at))) ?? true);
    const discovered = overlay === undefined ? scanned.flatMap(([file, includes]) => Array.fromNullishOr(includes).map((found) => [file, found] as const)) : [];
    return { compiler: args, files: [...direct, ...affected], cache, discovered };
};

const Metal = {
    file: import.meta.filename,
    scope: { env: 'NX_METAL_INPUTS' },
    files: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.fromJsonString),
    version: { runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' },
    environment: ENVIRONMENT.map((env) => ({ env })),
    configuration: Config.all(Record.map(Struct.Record(ENVIRONMENT, Config.String), (string, name) => Config.option(string(name)).pipe(Config.map(Option.getOrUndefined)))),
    cacheable: (workspace: string, { config, group, environment }: { readonly config: string; readonly group: CompilerGroup; readonly environment: CompilerEnvironment }) => {
        const root = realpathSync(workspace);
        return (
            !mutableSearch(environment) &&
            [config, ...settings(workspace, config, environment).files, ...group.includes, ...group.inputs, ...group.units, ...group.headers].every((file) => {
                const at = resolve(root, file);
                return under(existsSync(at) ? realpathSync(at) : at, root);
            })
        );
    },
    settings,
    groups: (workspace: string, packages: readonly { readonly file: string; readonly decoded: SwiftPackage }[], { probes, includes: probeIncludes, headers: probeHeaders }: { readonly probes: readonly string[]; readonly includes: readonly string[]; readonly headers: readonly string[] }): readonly CompilerGroup[] => {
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
                    const listing = join(root, 'Inputs.xcfilelist');
                    const response = join(root, RESPONSE);
                    const listed = lines(absolute(listing)).map((at) => relative(workspace, resolve(workspace, root, at)));
                    const listedRoots = listed.filter(isDirectory);
                    const listedFiles = listed.filter((at) => !isDirectory(at));
                    const roots = [root, ...listedRoots];
                    const sourceFiles = target.sources.map((at) => join(pathOf(target), at)).filter((at) => at.endsWith('.metal'));
                    const units = ordered([...roots.flatMap((at) => globSync('**/*.metal', { cwd: absolute(at) }).map((shader) => join(at, shader))), ...listedFiles.filter((at) => at.endsWith('.metal')), ...sourceFiles])
                        .filter((at) => existsSync(absolute(at)))
                        .toSorted();
                    const imported = walk(target).filter((dependency) => dependency.module_type === 'SwiftTarget' && isDirectory(metalRoot(dependency)));
                    const native = [target, ...imported].flatMap(direct).filter((dependency) => dependency.module_type === 'ClangTarget' || dependency.module_type === 'SystemLibraryTarget');
                    const modules = ordered([target, ...native, ...native.flatMap(walk)]);
                    const publicRoots = modules.flatMap((dependency) => Array.fromNullishOr(headerRoots.get(dependency.name)));
                    const sourceRoots = sourceFiles.map(dirname);
                    const includeRoots = [...sourceRoots, ...publicRoots, ...imported.map(metalRoot)];
                    const search = modules.flatMap(({ name }) => searchPaths.get(name) ?? []);
                    const owned = ordered([...roots, ...includeRoots, ...listedFiles.map(dirname)]);
                    const headers = [...owned.map((at) => join(at, '**/*')), ...search.filter((at) => !owned.includes(at)).map((at) => join(at, owned.some((child) => under(child, at)) ? '*' : '**/*')), ...listedFiles];
                    return { name: target.name, root: pathOf(target), units, includes: ordered([...roots.filter(isDirectory), ...includeRoots, ...search]), headers: ordered(headers), inputs: [listing, response], ...(existsSync(absolute(response)) && { response }) };
                });
        });
        const assigned = new Set(libraries.flatMap(({ units }) => units));
        const units = ordered(probes)
            .filter((unit) => !assigned.has(unit))
            .toSorted();
        const supplied = libraries.flatMap(({ inputs }) => inputs.filter((at) => basename(at) === RESPONSE).map(dirname));
        const includes = probeIncludes.filter((at) => !supplied.includes(at));
        const headers = ordered([...probeHeaders.filter((pattern) => !supplied.some((root) => under(pattern, root))), ...units.map((unit) => join(dirname(unit), '**/*'))]);
        return [...libraries, ...(units.length === 0 ? [] : [{ units, includes, headers, inputs: [] }])];
    },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    Effect.gen(function* () {
        const {
            values: { config, trigger = [], deployment, manifest = [], include = [], header = [], input = [], response },
            positionals,
        } = parseArgs({
            allowPositionals: true,
            options: {
                config: { type: 'string' },
                trigger: { type: 'string', multiple: true },
                deployment: { type: 'string' },
                manifest: { type: 'string', multiple: true },
                include: { type: 'string', multiple: true },
                header: { type: 'string', multiple: true },
                input: { type: 'string', multiple: true },
                response: { type: 'string' },
            },
        });
        assert.ok(config !== undefined);
        const root = process.cwd();
        const standardInput = manifest.length > 0 ? yield* Effect.promise(() => text(process.stdin)) : '';
        const [selection = '', related = ''] = standardInput.split('\0\0');
        const [environment, cacheDirectory] = yield* Config.all([Metal.configuration, Config.option(Config.String('CACHE_DIR')).pipe(Config.map(Option.getOrUndefined))]).parse(ConfigProvider.fromEnv({ preserveEmptyStrings: true }));
        const changes =
            manifest.length > 0
                ? new Set(paths(selection))
                : yield* Config.schema(Metal.files, Metal.scope.env).pipe(
                      Config.withDefault(null),
                      Config.map((files) => (files === null ? null : new Set(files))),
                  );
        const eligible = new Set([...paths(selection), ...paths(related)].filter((file) => file.endsWith('.metal') && existsSync(file)));
        const catalog: readonly CompilerGroup[] = yield* Array.match(manifest, {
            onEmpty: () => Effect.succeed([{ units: positionals.filter(existsSync), includes: include, headers: header, inputs: input, ...(response === undefined ? {} : { response }) }]),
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
        const triggers = [...trigger, ...manifest, relative('.', Metal.file)];
        const selected = catalog
            .map((group) => select(group, { changes, config, triggers, environment }))
            .filter(({ direct, indirect }) => direct.length > 0 || indirect.length > 0)
            .map((chosen) => plan(chosen, { config, deployment, environment, cacheDirectory }));
        debug(
            'selected %j',
            selected.flatMap(({ files }) => files),
        );
        const width = Math.ceil(Number.sumAll(selected.map(({ files }) => files.length)) / availableParallelism());
        const jobs = selected.flatMap(({ compiler, files, cache }, group) =>
            Map.groupBy(files, (_, index) => Math.floor(index / width))
                .values()
                .map((chunk) => ({ compiler, chunk, group, track: cache !== undefined }))
                .toArray(),
        );
        const results = yield* Effect.forEach(
            jobs,
            ({ compiler: [tool, ...args], chunk, group, track }) =>
                Effect.forEach(['-fsyntax-only', '--analyze'], (mode) =>
                    Effect.promise(() => {
                        const deps = track && mode === '-fsyntax-only';
                        const child = spawn(tool, [...args, mode, ...(deps ? ['-MMD', '-MP', '-MT', 'shader', '-MF', '-'] : []), ...chunk], { stdio: ['ignore', 'pipe', 'pipe'] });
                        return Promise.all([once(child, 'close'), text(child.stdout), text(child.stderr)]).then(([, output, diagnostics]) => ({ group, diagnostics, passed: child.exitCode === 0, edges: deps && child.exitCode === 0 ? rules(chunk, output) : [] }));
                    }),
                ),
            { concurrency: availableParallelism() },
        );
        const reports = results.flat();
        yield* Effect.forEach(selected, ({ cache, discovered }, group) => cache?.save([...discovered, ...reports.flatMap((report) => (report.group === group ? report.edges : []))]) ?? Effect.void, { discard: true });
        const uniqueDiagnostics = new Map(
            reports.flatMap(({ diagnostics }) =>
                diagnostics
                    .split(/(?<!^In file included from [^\n]*\n)(?=^(?:In file included from |[^\n]+:\d+:\d+: (?:fatal )?(?:error|warning): |\d+ (?:error|warning)s? generated\.$))/mu)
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
