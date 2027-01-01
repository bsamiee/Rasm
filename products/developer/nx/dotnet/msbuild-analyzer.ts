import { userInfo } from 'node:os';
import { basename, dirname, format, join, parse, posix } from 'node:path';
import { arch, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Boolean, Cache, Config, Duration, Effect, Exit, FileSystem, flow, Iterable, Option, Schema, Stream, String, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { ChildProcess } from 'effect/process';
import { sharedDataDirectory } from 'nx/src/utils/cache-directory';
import { hashWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';

// --- [VALUES] --------------------------------------------------------------------------

const ENVIRONMENT = { DOTNET_CLI_USE_MSBUILD_SERVER: '0', MSBUILDDISABLENODEREUSE: '1', DOTNET_EnableDiagnostics_IPC: '0', DOTNET_EnableDiagnostics_Debugger: '0' } as const;
const MAX_CPU_COUNT = 'NX_DOTNET_MAX_CPU_COUNT';

const PROJECT = fileURLToPath(import.meta.resolve('#/msbuild/MsbuildAnalyzer.csproj'));
const PACKAGED = format({ dir: join(dirname(PROJECT), 'dist'), name: parse(PROJECT).name, ext: '.dll' });

const SDK_ROW = /^(?<version>\S+) \[(?<folder>.+)\]$/gmv;

// --- [TYPES] ---------------------------------------------------------------------------

const Marker = Schema.fromJsonString(Schema.Struct({ key: Schema.String, root: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readMarker = flow(NxWorkspace.readOptional, Effect.map(Option.flatMap(Schema.decodeUnknownOption(Marker))));
const encodeMarker = Schema.encodeEffect(Marker);
const timeToLive = <A, E>(exit: Exit.Exit<A, E>): Duration.Input => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero);

const sdks = Cache.makeWith(
    Effect.fnUntraced(function* (cwd: string) {
        const options = { cwd, env: ENVIRONMENT };
        const version = (yield* runProcess(['dotnet', '--version'], options)).stdout.trim();
        const directory = yield* runProcess(['dotnet', '--list-sdks'], options).pipe(
            Effect.map(({ stdout }) =>
                Iterable.findFirst(stdout.matchAll(SDK_ROW), ({ groups }) => groups?.['version'] === version).pipe(
                    Option.flatMapNullishOr(({ groups }) => groups?.['folder']),
                    Option.map((folder) => join(folder, version)),
                ),
            ),
            Effect.cachedWithTTL(timeToLive),
        );
        const managed = platform === 'darwin' ? Option.toArray(Option.map(yield* directory, (folder) => join(folder, 'dotnet.dll'))) : [];
        return { version, directory, cli: ['dotnet', ...managed] as const };
    }),
    { capacity: Infinity, requireServicesAt: 'lookup', timeToLive },
).pipe(Effect.runSync);

const settingsGlobs = (folder: string) => NxWorkspace.ancestorsOrSelf(folder).map((ancestor) => posix.join(escapeGlob(ancestor), '{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}'));

const locateEvaluator = Effect.fnUntraced(function* (workspaceRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    const missing = (expected: string) => NxError.of({ _tag: 'Missing', expected }, 'MSBuild');
    const dotnet = yield* Effect.promise(() => which('dotnet', { nothrow: true })).pipe(
        Effect.flatMap(Effect.fromNullishOr),
        Effect.mapError(() => missing('dotnet')),
    );
    const cwd = dirname(PROJECT);
    const folder = NxWorkspace.relativize(workspaceRoot, cwd);
    const [packaged, source] = yield* Effect.all([fs.exists(PACKAGED), fs.exists(PROJECT)], { concurrency: 'unbounded' });
    const editable = source && NxWorkspace.isContained(folder);
    const shipped = packaged ? Effect.succeed({ dotnet, binary: PACKAGED, program: Array.empty<string>(), sources: Array.empty<string>(), installed: [PACKAGED] }) : missing(NxWorkspace.relativize(workspaceRoot, PACKAGED));
    const published = Effect.gen(function* () {
        const program = [posix.join(escapeGlob(folder), '{*.csproj,**/*.cs,**/*.props,**/*.targets,packages.lock.json}')];
        const sources = [...program, ...settingsGlobs(folder), '.config/dotnet/*.{props,targets,globalconfig}'];
        const options = ['-property:RunAnalyzers=false'];
        const [host, sdk, digest] = yield* Effect.all([fs.realPath(dotnet), Cache.get(sdks, workspaceRoot), Effect.promise(() => hashWithWorkspaceContext(workspaceRoot, sources))], { concurrency: 'unbounded' });
        const store = join(dirname(sharedDataDirectory(workspaceRoot, 'cache')), parse(PROJECT).name);
        const key = hashArray([host, sdk.version, platform, arch, ...options, digest]);
        const directory = join(store, key);
        const active = join(store, 'active');
        const checkout = hashArray([workspaceRoot]);
        const marker = join(active, checkout);
        const binary = join(directory, basename(PACKAGED));
        const absent = Effect.map(fs.exists(binary), Boolean.not);
        const stale = Effect.zipWith(absent, readMarker(marker), (missingBinary, entry) => missingBinary || !Option.exists(entry, (value) => value.key === key && value.root === workspaceRoot), { concurrent: true });
        const publish = Effect.fnUntraced(function* (stage: string) {
            const output = join(stage, 'publish');
            yield* runProcess([...sdk.cli, 'publish', PROJECT, '--artifacts-path', join(stage, 'artifacts'), '--output', output, '-consoleLoggerParameters:ErrorsOnly;NoSummary', ...options], { cwd, env: ENVIRONMENT }).pipe(
                Effect.catchTag('ProcessError', (failure) => (String.hasNonWhitespace(failure.stdout) ? failure.withOutput({ stderr: failure.stdout }) : failure)),
            );
            yield* fs.remove(directory, { recursive: true, force: true });
            yield* fs.rename(output, directory);
        });
        const refresh = Effect.gen(function* () {
            const stage = yield* fs.makeTempDirectoryScoped({ directory: store });
            yield* Effect.when(publish(stage), absent);
            yield* fs.makeDirectory(active, { recursive: true });
            const staged = join(stage, checkout);
            yield* fs.writeFileString(staged, yield* encodeMarker({ key, root: workspaceRoot }));
            yield* fs.rename(staged, marker);
            const surviving = yield* Effect.forEach(
                (yield* NxWorkspace.listOptional(active)).filter((name) => name !== checkout),
                Effect.fnUntraced(function* (name) {
                    const file = join(active, name);
                    const decoded = yield* readMarker(file);
                    const alive = yield* Option.match(decoded, { onNone: () => Effect.succeed(false), onSome: (entry) => fs.exists(entry.root) });
                    return yield* alive ? Effect.succeed(Option.map(decoded, Struct.get('key'))) : Effect.as(fs.remove(file, { force: true }), Option.none<string>());
                }),
                { concurrency: 'unbounded' },
            );
            const live = new Set(['active', 'lock', basename(stage), key, ...Array.getSomes(surviving)]);
            const entries = (yield* NxWorkspace.listOptional(store)).filter((name) => !live.has(name));
            yield* Effect.forEach(entries, (name) => fs.remove(join(store, name), { recursive: true, force: true }), { discard: true });
        });
        yield* Effect.when(NxRuntime.lock(join(store, 'lock')).pipe(Effect.andThen(Effect.when(refresh, stale)), Effect.scoped), stale);
        return { dotnet, binary, program, sources, installed: [] };
    });
    return yield* editable ? published : shipped;
});

const MsbuildAnalyzer = {
    environment: ENVIRONMENT,
    variables: [MAX_CPU_COUNT],
    maxCpuCount: Config.option(Config.schema(Schema.Int.check(Schema.isGreaterThan(0)), MAX_CPU_COUNT)),
    encodeXml: (element: Xml.Element) => Stream.fromIterable(Xml.toEvents(element)).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString),
    escapeMSBuild: (text: string) => text.replaceAll(/[$%'\(\)*;?@]/gv, (character) => `%${character.charCodeAt(0).toString(16)}`),
    settingsGlobs,
    sdk: (workspaceRoot: string) => Cache.get(sdks, workspaceRoot),
    startCompilerServer: (workspaceRoot: string) =>
        Cache.get(sdks, workspaceRoot).pipe(
            Effect.flatMap(Struct.get('directory')),
            Effect.map(
                Option.map((folder) => {
                    const server = join(folder, 'Roslyn', 'bincore', 'VBCSCompiler.dll');
                    const pipe = hashArray([userInfo().username, server]);
                    return ChildProcess.make('dotnet', [server, `-pipename:${pipe}`], { cwd: dirname(server), env: ENVIRONMENT, extendEnv: true, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' }).pipe(Effect.flatMap(Struct.get('unref')), Effect.as(pipe));
                }),
            ),
            Effect.flatMap(Effect.transposeOption),
            Effect.scoped,
            Effect.when(Config.map(Config.all([Config.withDefault(Config.Boolean('UseSharedCompilation'), true), Config.option(Config.NonEmptyString('SharedCompilationId'))]), ([shared, compilationId]) => shared && Option.isNone(compilationId))),
            Effect.map(Option.flatten),
        ),
    locateEvaluator,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MsbuildAnalyzer };
