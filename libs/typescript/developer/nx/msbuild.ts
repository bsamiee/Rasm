import { userInfo } from 'node:os';
import { basename, dirname, format, join, parse, posix, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray, normalizePath } from '@nx/devkit';
import { FileLock, globWithWorkspaceContext, isCI, workspaceRootInner } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Config, DateTime, Duration, Effect, FileSystem, Function, Match, Option, Record, Result, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import which from 'which';
import { NxError } from '#/errors';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const ENVIRONMENT = { DOTNET_CLI_USE_MSBUILD_SERVER: '0', DOTNET_EnableDiagnostics_IPC: '0' } as const;
const OPTIONS = ['-property:RunAnalyzers=false', '-property:MSBuildEnableWorkloadResolver=false'];
const PACKAGED = fileURLToPath(import.meta.resolve('#/msbuild/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });
const KEPT = Duration.days(7);
const NUGET_CONFIGS = ['nuget.config', 'NuGet.config', 'NuGet.Config'];
const SOURCES = '{*.csproj,**/*.cs,packages.lock.json}';
const VERSION = /^<Version\b(?:[^"'>]|"[^"]*"|'[^']*')*>(?<body>(?:<!--[\s\S]*?-->|[^<])*?)<\/Version\s*>/dv;

// --- [TYPES] ---------------------------------------------------------------------------

const Mode = Schema.Struct({ ...Struct.Record(['configuration', 'packed'], Schema.String), ...Struct.Record(['outputs', 'published', 'documents'], Schema.Array(Schema.String)) });
const Limits = Schema.Struct({ NX_DOTNET_MAX_CPU_COUNT: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))) });
const Report = Schema.fromJsonString(
    Schema.Struct({
        nodes: Schema.Array(
            Schema.Struct({
                ...Struct.Record(['file', 'name', 'language', 'platform', 'targetExt', 'testResults', 'artifacts', 'artifactsName'], Schema.String),
                ...Struct.Record(['test', 'packable', 'publishable'], Schema.Boolean),
                ...Struct.Record(['version', 'testHost', 'benchHost'], Schema.NullOr(Schema.String)),
                ...Struct.Record(['frameworks', 'inputs', 'testInputs', 'supplied', 'assemblies', 'imports', 'bases', 'locks', 'restored', 'nativeAssets', 'testPackages', 'environment', 'runtime', 'checks'], Schema.Array(Schema.String)),
                platforms: Schema.Array(Schema.String).pipe(
                    Schema.decodeTo(Schema.Array(NxWorkspace.Platform), {
                        decode: SchemaGetter.transform((values: readonly string[]) => Option.all(values.map(NxWorkspace.platform)).pipe(Option.match({ onNone: Array.empty<typeof NxWorkspace.Platform.Type>, onSome: Array.dedupe }))),
                        encode: SchemaGetter.passthroughSubtype(),
                    }),
                ),
                projectType: Schema.Literals(['application', 'library']),
                benchmarks: Schema.Array(Schema.Struct({ ...Struct.Record(['configuration', 'framework', 'platform', 'suite'], Schema.String), arguments: Schema.Array(Schema.String) })),
                evaluated: Mode,
                declared: Schema.Array(Mode),
                implicit: Schema.Array(Schema.Struct({ name: Schema.String, ...Struct.Record(['linked', 'copied'], Schema.Boolean) })),
                references: Schema.Array(Schema.Struct({ ...Struct.Record(['root', 'declared'], Schema.String), ...Struct.Record(['linked', 'copied', 'namedOutput'], Schema.Boolean) })),
                packages: Schema.Array(Schema.Struct({ id: Schema.String, version: Schema.String, hash: Schema.String, direct: Schema.Boolean, dependencies: Schema.Array(Schema.String) })),
                releases: Schema.NullOr(Schema.Struct({ shipped: Schema.String, unshipped: Schema.String })),
            }),
        ),
        solutions: Schema.Record(Schema.String, Schema.Struct(Struct.Record(['members', 'inputs', 'upgrade', 'configurations'], Schema.Array(Schema.String)))),
        failures: Schema.Array(Schema.Struct({ file: Schema.String, message: Schema.String })),
        ...Struct.Record(['probed', 'variables'], Schema.Array(Schema.String)),
    }),
);
const Outcomes = Schema.fromJsonString(Schema.Struct({ projects: Schema.Record(Schema.String, Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, startTime: Schema.Finite, endTime: Schema.Finite })), batchErrors: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = Effect.fnUntraced(function* (workspaceRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    const [host, packaged, editable] = yield* Effect.all([Effect.promise(() => which('dotnet', { nothrow: true })), fs.exists(PACKAGED), fs.exists(PROJECT)], { concurrency: 'unbounded' });
    return Result.fromNullishOr(host, () => NxError.of({ _tag: 'Missing', expected: 'dotnet' }, 'MSBuild')).pipe(
        Result.flatMap((dotnet) => (editable || packaged ? Result.succeed({ dotnet, editable }) : Result.fail(NxError.of({ _tag: 'Missing', expected: NxWorkspace.relativize(workspaceRoot, PACKAGED) }, 'MSBuild')))),
    );
});

const launch = Effect.fnUntraced(function* (workspaceRoot: string, { dotnet, editable }: { readonly dotnet: string; readonly editable: boolean }) {
    const fs = yield* FileSystem.FileSystem;
    const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
    const project = dirname(PROJECT);
    const folder = NxWorkspace.relativize(workspaceRoot, project);
    const host = yield* fs.realPath(dotnet).pipe(Effect.orElseSucceed(() => dotnet));
    const sources = editable ? (yield* fs.glob([SOURCES, '!{bin,obj,dist}/**'], { root: project })).toSorted().map((file) => join(project, file)) : [];
    const expired = (subject: string) => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, NxWorkspace.relativize(workspaceRoot, subject));
    const spawned = { cwd: project, env: ENVIRONMENT };
    const published = Effect.gen(function* () {
        const checkout = workspaceRootInner(project, project);
        const { stdout: definition } = yield* run([dotnet, 'msbuild', PROJECT, '-preprocess', '-property:ImportProjectExtensionProps=false', '-property:ImportProjectExtensionTargets=false', ...OPTIONS], spawned);
        const read = yield* Effect.forEach(
            [...sources, ...NxWorkspace.ancestorsOrSelf(project).flatMap((at) => NUGET_CONFIGS.map((name) => join(at, name)))],
            (file) =>
                Effect.map(
                    NxWorkspace.read(file),
                    Option.map((text) => [NxWorkspace.relativize(checkout, file), text]),
                ),
            { concurrency: 'unbounded' },
        );
        const store = yield* Config.NonEmptyString('XDG_CACHE_HOME').pipe(
            Config.withDefault(join(userInfo().homedir, '.cache')),
            Config.map((base) => join(base, parse(PACKAGED).name)),
        );
        const directory = join(store, hashArray([definition.replaceAll(checkout, ''), ...OPTIONS, ...Array.getSomes(read).flat()]));
        const binary = join(directory, basename(PACKAGED));
        const absent = Effect.map(fs.exists(binary), Boolean.not);
        const publish = Effect.gen(function* () {
            const stage = yield* fs.makeTempDirectoryScoped({ directory: store });
            const output = join(stage, 'publish');
            const { subject, stdout, stderr } = yield* run([dotnet, 'publish', PROJECT, '--artifacts-path', join(stage, 'artifacts'), '--output', output, ...OPTIONS], spawned);
            yield* fs.access(join(output, basename(binary))).pipe(Effect.catchReason('PlatformError', 'NotFound', () => NxError.of({ _tag: 'Missing', expected: basename(binary) }, subject, `${stdout}${stderr}`)));
            yield* fs.rename(output, directory);
            const expiry = yield* DateTime.now.pipe(Effect.map(DateTime.subtractDuration(KEPT)));
            yield* Effect.forEach(
                yield* fs.readDirectory(store),
                (name) =>
                    fs.stat(join(store, name)).pipe(
                        Effect.flatMap(({ mtime }) => (Option.exists(mtime, (used) => DateTime.isLessThan(DateTime.fromDateUnsafe(used), expiry)) ? fs.remove(join(store, name), { recursive: true, force: true }) : Effect.void)),
                        Effect.ignore,
                    ),
                { discard: true },
            );
        });
        const claim = Effect.gen(function* () {
            yield* fs.makeDirectory(store, { recursive: true });
            const path = `${directory}.lock`;
            const lock = new FileLock(path);
            yield* Effect.uninterruptibleMask((restore) =>
                Effect.sync(() => lock.tryLock()).pipe(
                    Effect.tap((taken) => (taken ? Effect.void : restore(Effect.promise(() => lock.waitTimeout(Math.ceil(Duration.toMillis(limit))))).pipe(Effect.filterOrFail(Function.identity, () => expired(path))))),
                    Effect.repeat({ until: (taken) => taken }),
                    Effect.andThen(Effect.addFinalizer(() => Effect.sync(() => lock.unlock()))),
                ),
            );
            yield* Effect.when(publish, absent);
        });
        yield* claim.pipe(Effect.scoped, Effect.when(absent));
        const used = yield* DateTime.now.pipe(Effect.map(DateTime.toDateUtc));
        yield* fs.utimes(directory, used, used).pipe(Effect.ignore);
        return binary;
    });
    const runtime = yield* Effect.cached(editable ? published : Effect.succeed(PACKAGED));
    return {
        execute: (args: readonly string[], options: Parameters<typeof run>[1]) =>
            runtime.pipe(
                Effect.flatMap((binary) => run([dotnet, binary, ...args], { env: ENVIRONMENT, ...options }).pipe(Effect.map((result) => ({ ...result, binary })))),
                Effect.timeoutOrElse({ duration: limit, orElse: () => expired(PACKAGED) }),
            ),
        identity: editable && NxWorkspace.isContained(folder) ? { sources: [posix.join(escapeGlob(folder), SOURCES)], installed: [host] } : { sources: Array.empty<string>(), installed: [host, ...sources] },
    };
});

const analyze = Effect.fnUntraced(function* (workspaceRoot: string, found: { readonly dotnet: string; readonly editable: boolean }, files: readonly string[]) {
    const { execute, identity } = yield* launch(workspaceRoot, found);
    const { stdout, binary } = yield* execute([workspaceRoot], { cwd: workspaceRoot, stdin: Stream.encodeText(Stream.make(files.join('\n'))) });
    const decoded = yield* NxWorkspace.decode(Report, NxWorkspace.relativize(workspaceRoot, binary))(stdout);
    const probed = Array.dedupe(decoded.probed.map((at) => NxWorkspace.relativize(workspaceRoot, at)).filter((at) => NxWorkspace.isContained(at) && at !== '.'));
    const candidates = Array.dedupe([...probed, ...decoded.nodes.flatMap(({ inputs, testInputs, supplied }) => [...inputs, ...testInputs, ...supplied]), ...Record.values(decoded.solutions).flatMap(({ inputs, upgrade }) => [...inputs, ...upgrade])]);
    const tracked = new Set(yield* Array.match(candidates, { onEmpty: () => Effect.succeed(Array.empty<string>()), onNonEmpty: (globs) => Effect.promise(() => globWithWorkspaceContext(workspaceRoot, globs.map(escapeGlob))) }));
    const track = (listed: readonly string[]) => listed.filter((at) => tracked.has(at));
    return {
        ...decoded,
        nodes: decoded.nodes.map(Struct.evolve({ inputs: track, testInputs: track, supplied: track })),
        solutions: Record.map(decoded.solutions, Struct.evolve({ inputs: track, upgrade: track })),
        probed: probed.filter((at) => !tracked.has(at)),
        identity: { ...identity, installed: Array.dedupe([...identity.installed, binary]) },
        binary,
    };
}, Effect.scoped);

const makeStamp =
    (identity: { readonly sources: readonly string[]; readonly installed: readonly string[] }, unseen: readonly string[] = [], variables: readonly string[] = []) =>
    (root: string, { files, installed = [], environment = [] }: { readonly files: readonly string[]; readonly installed?: readonly string[]; readonly environment?: readonly string[] }) => {
        const ancestors = NxWorkspace.ancestorsOrSelf(root);
        const ancestorSet = new Set(ancestors);
        return {
            sources: Array.dedupe([...ancestors.map((at) => posix.join(escapeGlob(at), `{*.props,*.targets,global.json,${NUGET_CONFIGS.join(',')}}`)), ...[...files, ...unseen.filter((at) => NxWorkspace.isContained(posix.relative(root, at)) || ancestorSet.has(posix.dirname(at)))].map(escapeGlob), ...identity.sources]),
            installed: Array.dedupe([...identity.installed, ...installed]),
            executables: ['dotnet'],
            environment: [...Array.dedupe(['DOTNET_ROOT', ...Struct.keys(Limits.fields), ...environment]), ...Array.dedupe(variables.map(String.toUpperCase)).map((ignoreCase) => ({ ignoreCase }))],
        };
    };

const decodeVersion = ({ text, file }: { readonly text: string; readonly file: string }) =>
    Stream.make(text).pipe(
        Stream.pipeThroughChannel(Xml.decodeString({ positions: true })),
        Stream.runFold(
            () => ({ path: Array.empty<string>(), open: Option.none<{ readonly start: Xml.StartElement; readonly value: string }>(), last: Option.none<{ readonly start: Xml.StartElement; readonly value: string }>() }),
            (state, event) =>
                Match.value(event).pipe(
                    Match.tag('StartElement', (start) => ({ ...state, path: [...state.path, start.name], open: start.name === 'Version' && state.path.length === 2 && state.path[1] === 'PropertyGroup' ? Option.some({ start, value: '' }) : state.open })),
                    Match.tag('Text', ({ text: chunk }) => ({ ...state, open: Option.map(state.open, (held) => ({ ...held, value: `${held.value}${chunk}` })) })),
                    Match.tag('EndElement', () => ({
                        path: state.path.slice(0, -1),
                        open: state.path.length === 3 ? Option.none() : state.open,
                        last:
                            state.path.length === 3
                                ? state.open.pipe(
                                      Option.filter(({ value }) => String.isNonEmpty(value.trim())),
                                      Option.orElse(() => state.last),
                                  )
                                : state.last,
                    })),
                    Match.orElse(() => state),
                ),
        ),
        Effect.flatMap(({ last }) =>
            Option.gen(function* () {
                const { start, value } = yield* last;
                const line = yield* Option.fromUndefinedOr(start.line);
                const column = yield* Option.fromUndefinedOr(start.column);
                const lineStart = yield* line === 1
                    ? Option.some(Number(text.startsWith('\uFEFF')))
                    : Option.fromUndefinedOr(
                          text
                              .matchAll(/\r\n?|\n/gv)
                              .drop(line - 2)
                              .next().value,
                      ).pipe(Option.map((ending) => ending.index + ending[0].length));
                const tag = lineStart + column - 1;
                const [from, to] = yield* Option.fromUndefinedOr(VERSION.exec(text.slice(tag))?.indices?.groups?.['body']);
                return { version: value.trim(), start: tag + from, end: tag + to };
            }).pipe(Effect.fromOption(() => NxError.of({ _tag: 'Missing', expected: 'Version in a PropertyGroup' }, file))),
        ),
    );

const MSBuild = {
    environment: ENVIRONMENT,
    maxCpuCount: Config.schema(Limits).pipe(Config.option, Config.map(Option.flatMap(Struct.get('NX_DOTNET_MAX_CPU_COUNT')))),
    evaluate: Effect.fnUntraced(function* ({ workspaceRoot, evaluations }: { readonly workspaceRoot: string; readonly evaluations: Map<string, ReturnType<typeof analyze>> }, matched: Array.NonEmptyReadonlyArray<string>) {
        return yield* Result.match(yield* locate(workspaceRoot), {
            onFailure: (error) => Effect.succeed(Result.fail({ error, stamp: makeStamp({ sources: [], installed: [PACKAGED] }) })),
            onSuccess: Effect.fnUntraced(function* (found) {
                const own: ReturnType<typeof analyze> = yield* Effect.suspend(() => {
                    const claimed = matched.filter((file) => evaluations.get(file) === own);
                    return analyze(workspaceRoot, found, claimed).pipe(Effect.tapCause(() => Effect.forEach(claimed, (file) => Effect.sync(() => evaluations.delete(file)))));
                }).pipe(Effect.cached);
                const parts = yield* Effect.all(Array.dedupe(Array.map(matched, (file) => evaluations.getOrInsert(file, own))), { concurrency: 'unbounded' });
                const { identity, binary } = Array.headNonEmpty(parts);
                return Result.succeed({
                    report: { nodes: Array.dedupeWith(parts.flatMap(Struct.get('nodes')), (left, right) => left.file === right.file), solutions: Record.fromEntries(parts.flatMap(({ solutions }) => Record.toEntries(solutions))), failures: parts.flatMap(Struct.get('failures')) },
                    stamp: makeStamp(identity, Array.dedupe(parts.flatMap(Struct.get('probed'))), parts.flatMap(Struct.get('variables'))),
                    upgrade: (root: string, solution: string, workloads?: string) => {
                        const apply = ['dotnet', normalizePath(relative(resolve(workspaceRoot, root), binary)), 'upgrade', solution, ...(workloads === undefined ? [] : ['--workloads', posix.relative(root, workloads)])] as const;
                        return { apply, preview: [...apply, '--dry-run'] as const, env: ENVIRONMENT };
                    },
                });
            }),
        });
    }),
    results: Effect.fnUntraced(function* (workspaceRoot: string) {
        const found = yield* locate(workspaceRoot).pipe(Effect.flatMap(Effect.fromResult));
        const { execute } = yield* launch(workspaceRoot, found);
        const decode = NxWorkspace.decode(Outcomes, NxWorkspace.relativize(workspaceRoot, PACKAGED));
        return (log: string) => execute(['results', workspaceRoot, log], { cwd: workspaceRoot }).pipe(Effect.flatMap(({ stdout }) => decode(stdout)));
    }),
    version: {
        decode: decodeVersion,
        read: ({ manifest }: { readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }) => Effect.succeed(manifest.version),
        write: ({ text, manifest: { start, end } }: { readonly text: string; readonly manifest: Effect.Success<ReturnType<typeof decodeVersion>> }, version: string) => Effect.succeed(`${text.slice(0, start)}${version}${text.slice(end)}`),
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MSBuild };
