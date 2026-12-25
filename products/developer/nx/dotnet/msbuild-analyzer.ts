import { userInfo } from 'node:os';
import { basename, dirname, format, join, parse, posix } from 'node:path';
import { arch, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Boolean, Cache, Config, Effect, FileSystem, Iterable, Option, Schema, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { ChildProcess } from 'effect/process';
import { sharedDataDirectory } from 'nx/src/utils/cache-directory';
import { hashWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';

// --- [VALUES] --------------------------------------------------------------------------

const ENVIRONMENT = { DOTNET_CLI_USE_MSBUILD_SERVER: '0', DOTNET_EnableDiagnostics_IPC: '0' } as const;
const PACKAGED = fileURLToPath(import.meta.resolve('#/msbuild/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });
const SDK_ROW = /^(?<version>\S+) \[(?<folder>.+)\]$/gmv;
const sdkVersions = Cache.make({ lookup: (cwd: string) => Effect.map(runProcess(['dotnet', '--version'], { cwd, env: ENVIRONMENT }), Struct.get('stdout')), capacity: Number.POSITIVE_INFINITY, requireServicesAt: 'lookup' }).pipe(Effect.runSync);

// --- [TYPES] ---------------------------------------------------------------------------

const Variables = Schema.Struct({ NX_DOTNET_MAX_CPU_COUNT: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const settingsGlobs = (folder: string) => NxWorkspace.ancestorsOrSelf(folder).map((at) => posix.join(escapeGlob(at), '{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}'));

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
    const shipped = packaged ? Effect.succeed({ dotnet, binary: PACKAGED, sources: [], installed: [PACKAGED] }) : missing(NxWorkspace.relativize(workspaceRoot, PACKAGED));
    const published = Effect.gen(function* () {
        const sources = [posix.join(escapeGlob(folder), '{*.csproj,**/*.cs,packages.lock.json}'), ...settingsGlobs(folder), '.config/dotnet/*.{props,targets,globalconfig}', '**/buildTransitive/*.targets'];
        const options = ['-property:RunAnalyzers=false'];
        const [host, sdk, digest] = yield* Effect.all([fs.realPath(dotnet), Cache.get(sdkVersions, workspaceRoot), Effect.promise(() => hashWithWorkspaceContext(workspaceRoot, sources))], { concurrency: 'unbounded' });
        const store = join(dirname(sharedDataDirectory(workspaceRoot, 'cache')), parse(PROJECT).name);
        const directory = join(store, hashArray([host, sdk.trim(), platform, arch, ...options, digest]));
        const binary = join(directory, basename(PACKAGED));
        const absent = Effect.map(fs.exists(binary), Boolean.not);
        const publish = Effect.gen(function* () {
            const stage = yield* fs.makeTempDirectoryScoped({ directory: store });
            const output = join(stage, 'publish');
            yield* runProcess([dotnet, 'publish', PROJECT, '--artifacts-path', join(stage, 'artifacts'), '--output', output, '-consoleLoggerParameters:ErrorsOnly;NoSummary', ...options], { cwd, env: ENVIRONMENT }).pipe(Effect.catchTag('ProcessError', (failed) => failed.withOutput({ stderr: failed.stdout })));
            yield* fs.remove(directory, { recursive: true, force: true });
            yield* fs.rename(output, directory);
        });
        yield* NxRuntime.lock(`${directory}.lock`).pipe(Effect.andThen(Effect.when(publish, absent)), Effect.when(absent));
        return { dotnet, binary, sources, installed: [] };
    });
    return yield* editable ? Effect.scoped(published) : shipped;
});

const MsbuildAnalyzer = {
    environment: ENVIRONMENT,
    variables: Struct.keys(Variables.fields),
    maxCpuCount: Config.schema(Variables).pipe(Config.option, Config.map(Option.flatMap(Struct.get('NX_DOTNET_MAX_CPU_COUNT')))),
    encodeXml: (element: Xml.Element) => Stream.fromIterable(Xml.toEvents(element)).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString),
    escapeMSBuild: (text: string) => text.replaceAll(/[$%'\(\)*;?@]/gv, (character) => `%${character.charCodeAt(0).toString(16)}`),
    settingsGlobs,
    sdkVersion: (workspaceRoot: string) => Cache.get(sdkVersions, workspaceRoot),
    startCompilerServer: (workspaceRoot: string) =>
        Effect.all([Cache.get(sdkVersions, workspaceRoot), runProcess(['dotnet', '--list-sdks'], { cwd: workspaceRoot, env: ENVIRONMENT })], { concurrency: 'unbounded' }).pipe(
            Effect.map(([version, { stdout }]) =>
                Iterable.findFirst(stdout.matchAll(SDK_ROW), ({ groups }) => groups?.['version'] === version.trim()).pipe(
                    Option.flatMapNullishOr(({ groups }) => groups?.['folder']),
                    Option.map((folder) => join(folder, version.trim(), 'Roslyn', 'bincore', 'VBCSCompiler.dll')),
                    Option.map((server) => ({ server, pipe: hashArray([userInfo().username, server]) })),
                    Option.map(({ server, pipe }) => ChildProcess.make('dotnet', [server, `-pipename:${pipe}`], { cwd: dirname(server), env: ENVIRONMENT, extendEnv: true, stdin: 'ignore', stdout: 'ignore', stderr: 'ignore' }).pipe(Effect.flatMap(Struct.get('unref')), Effect.as(pipe))),
                ),
            ),
            Effect.flatMap(Effect.transposeOption),
            Effect.scoped,
            Effect.when(Config.map(Config.all([Config.withDefault(Config.Boolean('UseSharedCompilation'), true), Config.option(Config.NonEmptyString('SharedCompilationId'))]), ([shared, stated]) => shared && Option.isNone(stated))),
            Effect.map(Option.flatten),
        ),
    locateEvaluator,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MsbuildAnalyzer };
