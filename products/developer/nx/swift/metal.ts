import assert from 'node:assert/strict';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { hash } from 'node:crypto';
import { once } from 'node:events';
import { existsSync, globSync, mkdirSync, mkdtempDisposableSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { availableParallelism, devNull, tmpdir } from 'node:os';
import { basename, dirname, join, matchesGlob, relative, resolve } from 'node:path';
import process from 'node:process';
import { text } from 'node:stream/consumers';
import { debuglog, parseArgs } from 'node:util';
import { Config, Effect, Option, Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Metal = {
    file: import.meta.filename,
    scope: { env: 'NX_METAL_INPUTS' },
    files: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.fromJsonString),
    version: { runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' },
} as const;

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
    const [cache, ...search] = Effect.runSync(Config.all(['CACHE_DIR', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT', 'DEVELOPER_DIR', 'TOOLCHAINS'].map((name) => Config.String(name).pipe(Config.withDefault('')))));
    if (cache === undefined || cache === '' || sources.length === 0) {
        return;
    }
    const inputs = globSync([...patterns], { withFileTypes: true })
        .filter((entry) => entry.isFile() && !entry.name.endsWith('.metal') && entry.name !== 'metal.rsp')
        .map((entry) => join(entry.parentPath, entry.name))
        .toSorted();
    const contents = (at: string) => (existsSync(at) ? hash('sha256', readFileSync(at)) : undefined);
    const snapshot = new Map([...inputs, ...sources, ...settings].map((at) => [at, contents(at)] as const));
    const context = fingerprint([process.cwd(), ...search, ...inputs, contents(Metal.file), execFileSync('xcrun', ['--sdk', 'macosx', 'metal', '--version'], { encoding: 'utf-8' }), execFileSync('xcrun', ['--sdk', 'macosx', '--show-sdk-build-version'], { encoding: 'utf-8' })]);
    return (compiler: readonly string[], config: readonly string[]) => {
        const path = join(cache, 'metal', fingerprint(compiler));
        const cached = (existsSync(path) ? Option.getOrUndefined(Schema.decodeOption(Index)(readFileSync(path, 'utf-8'))) : undefined) ?? {};
        const digest = (unit: string, entries: readonly string[]) => fingerprint([context, snapshot.get(unit), ...config.map((at) => snapshot.get(at)), ...entries.flatMap((at) => [at, snapshot.get(at) ?? contents(at)])]);
        return {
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

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    const {
        values: { config, trigger = [], deployment, settings, include = [], header = [] },
        positionals,
    } = parseArgs({
        allowPositionals: true,
        options: { config: { type: 'string' }, trigger: { type: 'string', multiple: true }, deployment: { type: 'string' }, settings: { type: 'string' }, include: { type: 'string', multiple: true }, header: { type: 'string', multiple: true } },
    });
    assert.ok(config !== undefined);
    // hk already applied command-line and workspace exclusions to both lists.
    const [selection = '', related = ''] = positionals.length === 0 ? (await text(process.stdin)).split('\0\0') : [];
    const changes =
        positionals.length === 0
            ? new Set(paths(selection))
            : await Effect.runPromise(
                  Config.schema(Metal.files, Metal.scope.env).pipe(
                      Config.withDefault(null),
                      Config.map((files) => (files === null ? null : new Set(files))),
                  ),
              );
    const changed = changes ?? new Set<string>();
    const all = changes === null || [config, ...trigger, relative('.', Metal.file), ...(settings === undefined ? [] : [settings])].some((file) => changed.has(file));
    const headers = all ? [] : [...changed].filter((file) => !file.endsWith('.metal') && basename(file) !== 'metal.rsp' && header.some((pattern) => matchesGlob(file, pattern)));
    const defaults = [...changed].filter((file) => basename(file) === 'metal.rsp').map(dirname);
    const wide = all || headers.length > 0 || defaults.length > 0;
    const catalog = positionals.length > 0 ? positionals : [...changed, ...paths(related)];
    const sources = [...new Set(catalog.filter((at) => (wide || changed.has(at)) && at.endsWith('.metal') && existsSync(at)))];
    const responses = include.map((at) => `${at}/metal.rsp`).filter(existsSync);
    const configured = settings === undefined ? undefined : /^MACOSX_DEPLOYMENT_TARGET\s*=\s*(?<version>\S+)/mu.exec(readFileSync(settings, 'utf-8'))?.groups?.['version'];
    const version = configured ?? deployment;
    const flags = [...(version === undefined ? [] : [`-mmacosx-version-min=${version}`]), ...include.map((dir) => `-I${dir}`)];
    const load = inventory(sources, header, [config, ...responses]);
    // Reveal fallback includes even on a cold checkout. Only the dependency probe sees deleted headers.
    const removed = headers.filter((at) => !existsSync(at));
    using folder = removed.length === 0 ? undefined : mkdtempDisposableSync(join(tmpdir(), 'metal-'));
    const overlay = folder === undefined ? undefined : join(folder.path, 'includes.json');
    if (overlay !== undefined) {
        const roots = removed.map((at) => ({ type: 'file', name: resolve(at), 'external-contents': devNull }));
        writeFileSync(overlay, Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))({ version: 0, 'use-external-names': false, roots }));
    }
    const selected = Array.from(
        Map.groupBy(sources, (file) => responses.find((at) => file.startsWith(`${dirname(at)}/`))),
        ([response, files]) => {
            const compiler = ['xcrun', '-sdk', 'macosx', 'metal', '--config', config, ...(response === undefined ? [] : [`@${response}`]), ...flags, '-x', 'metal'] as const;
            const cache = load?.(compiler, response === undefined ? [config] : [config, response]);
            const direct = Map.groupBy(files, (file) => all || changed.has(file) || defaults.some((root) => file.startsWith(`${root}/`)));
            const indirect = headers.length > 0 ? (direct.get(false) ?? []) : [];
            const known = new Map(indirect.map((file) => [file, overlay === undefined ? cache?.lookup(file) : undefined] as const));
            const dirty = indirect.filter((file) => known.get(file) === undefined);
            debuglog('metal')('discover %j', dirty);
            const scanned = dirty.length === 0 ? [] : discover(dirty, [...compiler, ...(overlay === undefined ? [] : ['-ivfsoverlay', overlay])]);
            const edges = new Map([...known, ...scanned]);
            const affected = indirect.filter((file) => edges.get(file)?.some((at) => changed.has(at)) ?? true);
            return { compiler, files: [...(direct.get(true) ?? []), ...affected], cache, scanned };
        },
    );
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
    selected.forEach(({ cache, scanned }, group) => {
        const discovered = overlay === undefined ? scanned.flatMap(([file, edges]) => (edges === undefined ? [] : [[file, edges] as const])) : [];
        cache?.save([...discovered, ...reports.flatMap((report) => (report.group === group ? report.edges : []))]);
    });
    const diagnostics = new Map(reports.flatMap((report) => messages(report.diagnostics)));
    process.stderr.write([...diagnostics.values()].join(''));
    process.exitCode = reports.every(({ passed }) => passed) ? 0 : 1;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metal };
