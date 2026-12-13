import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { hash } from 'node:crypto';
import { once } from 'node:events';
import { existsSync, globSync, mkdirSync, mkdtempDisposableSync, readFileSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { availableParallelism, devNull, tmpdir } from 'node:os';
import { basename, dirname, isAbsolute, join, matchesGlob, relative, resolve, sep } from 'node:path';
import process from 'node:process';
import { text } from 'node:stream/consumers';
import { debuglog, parseArgs } from 'node:util';
import { Config, Effect, Option, Record, Schema } from 'effect';
import type { SwiftPackage } from '#/swift-package';

// --- [MODELS] --------------------------------------------------------------------------

interface CompilerGroup {
    readonly name?: string;
    readonly root?: string;
    readonly units: readonly string[];
    readonly includes: readonly string[];
    readonly headers: readonly string[];
    readonly inputs: readonly string[];
    readonly response?: string;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const LISTING = 'Inputs.xcfilelist';
const RESPONSE = 'metal.rsp';
const ENVIRONMENT = ['CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT', 'DEVELOPER_DIR', 'TOOLCHAINS', 'XCODE_XCCONFIG_FILE'] as const;
const environment = ENVIRONMENT.map((env) => ({ env }));
const mutableSearch = () => ENVIRONMENT.slice(0, 3).some((name) => Boolean(process.env[name]));
const fallbackSettings = (config: string) => join(dirname(config), 'xcode.xcconfig');
const ordered = <A>(values: readonly A[]) => [...new Set(values)];
const under = (at: string, root: string) => at === root || at.startsWith(`${root}${sep}`);
const entries = (at: string) => (existsSync(at) ? readFileSync(at, 'utf-8').split(/\r\n?|\n/u).filter(Boolean) : []);

const groups = (
    workspace: string,
    packages: readonly { readonly file: string; readonly decoded: SwiftPackage }[],
    probes: readonly string[],
    probeIncludes: readonly string[],
    probeHeaders: readonly string[],
): readonly CompilerGroup[] => {
    const absolute = (at: string) => resolve(workspace, at);
    const isDirectory = (at: string) => statSync(absolute(at), { throwIfNoEntry: false })?.isDirectory() === true;
    const filesIn = (at: string) => globSync('**/*.metal', { cwd: absolute(at) }).map((file) => join(at, file));
    const libraries = packages.flatMap(({ file, decoded: { dumped, described } }) => {
        const folder = dirname(file);
        const declared = new Map(dumped.targets.map((target) => [target.name, target]));
        const targets = new Map(described.targets.map((target) => [target.name, target]));
        const pathOf = ({ path }: { readonly path: string }) => join(folder, path);
        const metalRoot = (target: { readonly path: string }) => join(pathOf(target), 'Metal');
        const direct = ({ target_dependencies }: { readonly target_dependencies: readonly string[] }) => target_dependencies.flatMap((name) => {
            const target = targets.get(name);
            return target === undefined ? [] : [target];
        });
        const walk = (start: SwiftPackage['described']['targets'][number]) => {
            const seen = new Set([start]);
            const descend = (target: typeof start): readonly (typeof start)[] => direct(target).flatMap((dependency) => seen.has(dependency) ? [] : (seen.add(dependency), [dependency, ...descend(dependency)]));
            return descend(start);
        };
        const headerRoot = (target: SwiftPackage['described']['targets'][number]) => {
            switch (target.module_type) {
                case 'ClangTarget': return join(pathOf(target), declared.get(target.name)?.publicHeadersPath ?? 'include');
                case 'SystemLibraryTarget': return pathOf(target);
                default: return undefined;
            }
        };
        return described.targets.flatMap((target): CompilerGroup[] => {
            if (!declared.get(target.name)?.pluginUsages?.some(({ plugin }) => plugin?.[0] === 'MetalShaderPlugin')) {
                return [];
            }
            const root = metalRoot(target);
            const listing = join(root, LISTING);
            const response = join(root, RESPONSE);
            const listed = entries(absolute(listing)).map((at) => relative(workspace, resolve(workspace, root, at)));
            const listedRoots = listed.filter(isDirectory);
            const listedFiles = listed.filter((at) => !isDirectory(at));
            const roots = [root, ...listedRoots];
            const sourceFiles = target.sources.map((at) => join(pathOf(target), at)).filter((at) => at.endsWith('.metal'));
            const units = ordered([...roots.flatMap(filesIn), ...listedFiles.filter((at) => at.endsWith('.metal')), ...sourceFiles]).filter((at) => existsSync(absolute(at))).toSorted();
            const imported = walk(target).filter((dependency) => dependency.module_type === 'SwiftTarget' && isDirectory(metalRoot(dependency)));
            const native = [target, ...imported].flatMap(direct).filter((dependency) => dependency.module_type === 'ClangTarget' || dependency.module_type === 'SystemLibraryTarget');
            const modules = ordered([target, ...native, ...native.flatMap(walk)]);
            const publicRoots = modules.flatMap((dependency) => {
                const at = headerRoot(dependency);
                return at === undefined ? [] : [at];
            });
            const sourceRoots = sourceFiles.map(dirname);
            const headerRoots = [...sourceRoots, ...publicRoots, ...imported.map(metalRoot)];
            const search = modules.filter(({ module_type }) => module_type === 'ClangTarget').flatMap((module) =>
                (declared.get(module.name)?.settings ?? []).flatMap(({ kind: { headerSearchPath } }) => headerSearchPath === undefined ? [] : [join(pathOf(module), headerSearchPath.value)]),
            );
            const owned = ordered([...roots, ...headerRoots, ...listedFiles.map(dirname)]);
            const headers = [
                ...owned.map((at) => join(at, '**/*')),
                ...search.filter((at) => !owned.includes(at)).map((at) => join(at, owned.some((child) => under(child, at)) ? '*' : '**/*')),
                ...listedFiles,
            ];
            return [{ name: target.name, root: pathOf(target), units, includes: ordered([...roots.filter(isDirectory), ...headerRoots, ...search]), headers: ordered(headers), inputs: [listing, response], ...(existsSync(absolute(response)) && { response }) }];
        });
    });
    const assigned = new Set(libraries.flatMap(({ units }) => units));
    const units = ordered(probes).filter((unit) => !assigned.has(unit)).toSorted();
    const supplied = new Set(libraries.flatMap(({ response, inputs }) => response === undefined ? inputs.filter((at) => basename(at) === RESPONSE).map(dirname) : [dirname(response)]));
    const includes = probeIncludes.filter((at) => !supplied.has(at));
    const headers = ordered([...probeHeaders, ...units.map((unit) => join(dirname(unit), '**/*'))]);
    return [...libraries, ...(units.length === 0 ? [] : [{ units, includes, headers, inputs: [] }])];
};

const paths = (value: string) => value.split('\0').filter(Boolean).map((at) => relative('.', at));

const messages = (diagnostics: string) =>
    diagnostics.split(/(?<!^In file included from [^\n]*\n)(?=^(?:In file included from |[^\n]+:\d+:\d+: (?:fatal )?(?:error|warning): |\d+ (?:error|warning)s? generated\.$))/mu)
        .filter(Boolean)
        .map((block) => [block.replace(/^(?:In file included from [^\n]*\n)+/u, ''), block] as const);

// -MP emits one unwrapped target per transitive input, even with duplicate basenames.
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
    if (report.error !== undefined) {
        throw report.error;
    }
    const entries = rules(files, report.stdout);
    if (report.status === 0 && entries.length === files.length) {
        return entries;
    }
    // Isolate failed probes, so one broken include doesn't expand the other units in its batch.
    const middle = Math.floor(files.length / 2);
    return middle === 0 ? files.map((file) => [file, undefined]) : [files.slice(0, middle), files.slice(middle)].flatMap((part) => discover(part, [tool, ...args]));
};

const Index = Schema.Record(Schema.String, Schema.Struct({ digest: Schema.String, headers: Schema.Array(Schema.String) })).pipe(Schema.fromJsonString);
const encodeInputs = Schema.encodeSync(Schema.String.pipe(Schema.NullOr, Schema.Array, Schema.fromJsonString));
const fingerprint = (values: readonly (string | undefined)[]) => hash('sha256', encodeInputs(values.map((value) => value ?? null)));

// Cache compiler include edges, never verdicts. Even adding a header can change which file resolves first.
const inventory = (sources: readonly string[], patterns: readonly string[], settings: readonly string[]) => {
    const cache = process.env['CACHE_DIR'];
    if (!cache || sources.length === 0 || mutableSearch() || patterns.some(isAbsolute)) {
        return;
    }
    const inputs = globSync([...patterns], { withFileTypes: true })
        .filter((entry) => (entry.isFile() || entry.isSymbolicLink()) && !entry.name.endsWith('.metal') && entry.name !== RESPONSE)
        .map((entry) => join(entry.parentPath, entry.name))
        .toSorted();
    const contents = (at: string) => (existsSync(at) ? hash('sha256', readFileSync(at)) : undefined);
    const snapshot = new Map([...sources, ...settings].map((at) => [at, contents(at)] as const));
    const context = fingerprint([process.cwd(), ...ENVIRONMENT.map((name) => process.env[name]), ...inputs, contents(Metal.file), execFileSync('xcrun', ['--sdk', 'macosx', 'metal', '--version'], { encoding: 'utf-8' }).split('\n')[0], execFileSync('xcrun', ['--sdk', 'macosx', '--show-sdk-build-version'], { encoding: 'utf-8' })]);
    return (compiler: readonly string[], config: readonly string[]) => {
        const path = join(cache, 'metal', fingerprint(compiler));
        const cached = (existsSync(path) ? Option.getOrUndefined(Schema.decodeOption(Index)(readFileSync(path, 'utf-8'))) : undefined) ?? {};
        const digest = (unit: string, entries: readonly string[]) => fingerprint([context, snapshot.get(unit), ...config.map((at) => snapshot.get(at)), ...entries.flatMap((at) => [at, snapshot.get(at) ?? contents(at)])]);
        return {
            previous: (unit: string) => cached[unit]?.headers,
            lookup: (unit: string) => {
                const entry = cached[unit];
                return entry !== undefined && entry.digest === digest(unit, entry.headers) ? entry.headers : undefined;
            },
            save: (updates: readonly (readonly [string, readonly string[]])[]) => {
                const index = Record.fromEntries(updates.map(([file, headers]) => [file, { digest: digest(file, headers), headers }] as const));
                if (Record.toEntries(index).some(([file, entry]) => cached[file]?.digest !== entry.digest)) {
                    mkdirSync(dirname(path), { recursive: true });
                    const staging = `${path}.${process.pid}`;
                    writeFileSync(staging, Schema.encodeSync(Index)({ ...Record.filter(cached, (_, file) => existsSync(file)), ...index }));
                    renameSync(staging, path);
                }
            },
        };
    };
};

const settings = (workspace: string, config: string) => {
    const seen = new Set<string>();
    const read = (file: string): readonly string[] => {
        if (seen.has(file)) {
            return [];
        }
        seen.add(file);
        return entries(resolve(workspace, file)).flatMap((line) => {
            const quoted = /^\s*#include\??\s+"([^"]+)"/u.exec(line)?.[1];
            if (quoted !== undefined) {
                return read(relative(workspace, resolve(workspace, dirname(file), quoted)));
            }
            const value = /^\s*MACOSX_DEPLOYMENT_TARGET\s*=\s*(\d+(?:\.\d+)*)/u.exec(line)?.[1];
            return value === undefined ? [] : [value];
        });
    };
    const override = process.env['XCODE_XCCONFIG_FILE'];
    const fallback = read(fallbackSettings(config)).at(-1);
    const version = (override ? read(relative(workspace, resolve(workspace, override))).at(-1) : undefined) ?? fallback;
    return { files: [...seen], version };
};

const select = (group: CompilerGroup, changes: ReadonlySet<string> | null, config: string, triggers: readonly string[], deployment: string | undefined) => {
    const effective = settings(process.cwd(), config);
    const options = [config, ...group.inputs, ...effective.files, ...triggers];
    const changed = changes ?? new Set<string>();
    const all = changes === null || options.some((file) => changed.has(file));
    const headers = all ? [] : [...changed].filter((file) => !file.endsWith('.metal') && basename(file) !== RESPONSE && group.headers.some((pattern) => file === pattern || matchesGlob(file, pattern)));
    const direct = group.units.filter((file) => all || changed.has(file));
    const indirect = headers.length > 0 ? group.units.filter((file) => !changed.has(file)) : [];
    if (direct.length === 0 && indirect.length === 0) {
        return [];
    }
    const version = effective.version ?? deployment;
    const args = ['xcrun', '--sdk', 'macosx', 'metal', ...(version === undefined ? [] : [`-mmacosx-version-min=${version}`]), '--config', config, ...(group.response === undefined ? [] : [`@${group.response}`]), ...group.includes.map((at) => `-I${at}`), '-x', 'metal'] as const;
    const cache = inventory(group.units, group.headers, options)?.(args, options);
    // Reveal fallback includes even on a cold checkout. Only the dependency probe sees deleted headers.
    const removed = headers.filter((at) => !existsSync(at));
    using folder = removed.length === 0 ? undefined : mkdtempDisposableSync(join(tmpdir(), 'metal-'));
    const overlay = folder === undefined ? undefined : join(folder.path, 'includes.json');
    if (overlay !== undefined) {
        const roots = removed.map((at) => ({ type: 'file', name: resolve(at), 'external-contents': devNull }));
        writeFileSync(overlay, Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))({ version: 0, 'use-external-names': false, roots }));
    }
    const known = new Map(indirect.map((file) => [file, overlay === undefined ? cache?.lookup(file) : undefined] as const));
    const dirty = indirect.filter((file) => known.get(file) === undefined);
    debuglog('metal')('discover %j', dirty);
    const scanned = dirty.length === 0 ? [] : discover(dirty, [...args, ...(overlay === undefined ? [] : ['-ivfsoverlay', overlay])]);
    const edges = new Map([...known, ...scanned]);
    const affected = indirect.filter((file) => (edges.get(file) ?? cache?.previous(file))?.some((at) => changed.has(at)) ?? true);
    const discovered = overlay === undefined ? scanned.flatMap(([file, includes]) => includes === undefined ? [] : [[file, includes] as const]) : [];
    return [{ compiler: args, files: [...direct, ...affected], cache, discovered }];
};

const Metal = {
    file: import.meta.filename,
    scope: { env: 'NX_METAL_INPUTS' },
    files: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.fromJsonString),
    version: { runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' },
    environment,
    cacheable: (workspace: string, config: string, group?: CompilerGroup) => !mutableSearch() && [...settings(workspace, config).files, ...(group?.includes ?? []), ...(group?.inputs ?? [])].every((file) => !file.startsWith(`..${sep}`) && !isAbsolute(file)),
    settings,
    groups,
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    const {
        values: { config, trigger = [], deployment, manifest = [], include = [], header = [], input = [], response },
        positionals,
    } = parseArgs({
        allowPositionals: true,
        options: { config: { type: 'string' }, trigger: { type: 'string', multiple: true }, deployment: { type: 'string' }, manifest: { type: 'string', multiple: true }, include: { type: 'string', multiple: true }, header: { type: 'string', multiple: true }, input: { type: 'string', multiple: true }, response: { type: 'string' } },
    });
    assert.ok(config !== undefined);
    const root = process.cwd();
    // hk already applied command-line and workspace exclusions to both lists.
    const [selection = '', related = ''] = manifest.length > 0 ? (await text(process.stdin)).split('\0\0') : [];
    const changes = manifest.length > 0
        ? new Set(paths(selection))
        : await Effect.runPromise(Config.schema(Metal.files, Metal.scope.env).pipe(Config.withDefault(null), Config.map((files) => files === null ? null : new Set(files))));
    const catalog = manifest.length > 0
        ? await (async () => {
            const [{ Runtime }, { SwiftPackage }] = await Promise.all([import('@rasm/nx/runtime'), import('#/swift-package')]);
            const eligible = new Set([...paths(selection), ...paths(related)].filter((file) => file.endsWith('.metal') && existsSync(file)));
            const packages = await Runtime(Effect.gen(function* () {
                const packages = yield* SwiftPackage.open(root, manifest);
                return yield* Effect.forEach(manifest, (file) => packages.read(file).pipe(Effect.map(({ decoded }) => ({ file, decoded }))));
            }));
            return Metal.groups(root, packages, [...eligible], include, header).map((group) => ({ ...group, units: group.units.filter((unit) => eligible.has(unit)) }));
        })()
        : [{ units: positionals.filter(existsSync), includes: include, headers: header, inputs: input, ...(response === undefined ? {} : { response }) }];
    const selected = catalog.flatMap((group) => select(group, changes, config, [...trigger, ...manifest, relative('.', Metal.file)], deployment));
    debuglog('metal')(
        'selected %j',
        selected.flatMap(({ files }) => files),
    );
    const width = Math.ceil(selected.reduce((count, group) => count + group.files.length, 0) / availableParallelism());
    // Analysis supplies -w. Collect both outcomes, with dependency output piggybacking on syntax checking.
    const jobs = selected.flatMap(({ compiler, files, cache }, group) => Array.from(Map.groupBy(files, (_, index) => Math.floor(index / width)).values(), (chunk) => ({ compiler, chunk, group, track: cache !== undefined })));
    const results = await Effect.runPromise(
        Effect.forEach(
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
        ),
    );
    const reports = results.flat();
    selected.forEach(({ cache, discovered }, group) => {
        cache?.save([...discovered, ...reports.flatMap((report) => (report.group === group ? report.edges : []))]);
    });
    const diagnostics = new Map(reports.flatMap((report) => messages(report.diagnostics)));
    process.stderr.write([...diagnostics.values()].join(''));
    process.exitCode = reports.every(({ passed }) => passed) ? 0 : 1;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metal };
