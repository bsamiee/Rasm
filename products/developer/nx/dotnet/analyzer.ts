import { basename, dirname, format, join, parse, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray, normalizePath } from '@nx/devkit';
import { hashFile, isCI } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Duration, Effect, FileSystem, Result, Schema, Stream, String } from 'effect';
import which from 'which';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGED = fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });
const SOURCES = '{*.csproj,**/*.cs,packages.lock.json}';
const SETTINGS = '{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}';
const ANCESTOR_CONFIGS = ['Directory.Build.props', 'Directory.Build.targets', 'Directory.Packages.props', 'global.json'] as const;
const ENVIRONMENT = { DOTNET_EnableDiagnostics_IPC: '0' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const owned = (files: readonly string[]) => files.map(normalizePath).filter((file) => !file.startsWith('obj/') && !file.startsWith('bin/'));

const computeDigest = Effect.fnUntraced(function* (projectDir: string) {
    const fs = yield* FileSystem.FileSystem;
    const own = owned(yield* fs.glob(SOURCES, { root: projectDir }))
        .toSorted()
        .map((file) => join(projectDir, file));
    const inherited = NxWorkspace.ancestorsOrSelf(projectDir).flatMap((folder) => ANCESTOR_CONFIGS.map((name) => join(folder, name)));
    const { stdout } = yield* run(['dotnet', '--version'], { cwd: projectDir, env: { DOTNET_EnableDiagnostics: '0' } });
    return hashArray([String.trim(stdout), ...Array.dedupe([...own, ...inherited]).map((file) => hashFile(file) ?? '')]);
});

const publishEditable = Effect.fnUntraced(function* (cwd: string) {
    const fs = yield* FileSystem.FileSystem;
    const store = NxWorkspace.dataDirectory(cwd, 'dotnet-analyzer');
    const digest = yield* computeDigest(dirname(PROJECT));
    const published = join(store, digest);
    const entry = join(published, basename(PACKAGED));
    const present = yield* fs.exists(entry);
    yield* present
        ? Effect.void
        : Effect.scoped(
              fs.makeDirectory(store, { recursive: true }).pipe(
                  Effect.andThen(fs.makeTempDirectoryScoped({ directory: store, prefix: '.stage-' })),
                  Effect.tap((stage) =>
                      run(['dotnet', 'publish', PROJECT, '--output', join(stage, digest), `-property:ArtifactsPath=${join(stage, 'artifacts')}`, '-property:RunAnalyzers=false'], { cwd, env: { DOTNET_EnableDiagnostics: '0' } }).pipe(
                          Effect.flatMap(({ subject, stdout, stderr }) =>
                              fs.exists(join(stage, digest, basename(PACKAGED))).pipe(
                                  Effect.filterOrFail(
                                      (written) => written,
                                      () => new Cause.UnknownError(undefined, `${subject} wrote no ${basename(PACKAGED)} into ${join(stage, digest)}\n${stdout}${stderr}`),
                                  ),
                              ),
                          ),
                      ),
                  ),
                  Effect.flatMap((stage) =>
                      fs.rename(join(stage, digest), published).pipe(
                          Effect.catchTag('PlatformError', (error) =>
                              fs.exists(entry).pipe(
                                  Effect.filterOrFail(
                                      (raced) => raced,
                                      () => error,
                                  ),
                              ),
                          ),
                      ),
                  ),
              ),
          ).pipe(
              Effect.andThen(NxWorkspace.list(store)),
              Effect.flatMap((entries) => Effect.forEach(entries, (held) => (held === digest || held.startsWith('.') ? Effect.void : fs.remove(join(store, held), { recursive: true })), { discard: true })),
          );
    return entry;
});

const evaluate = Effect.fnUntraced(function* (workspaceRoot: string, files: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const [dotnet, packaged, editable] = yield* Effect.all([Effect.tryPromise({ try: () => which('dotnet', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate dotnet on PATH') }), fs.exists(PACKAGED), fs.exists(PROJECT)], { concurrency: 'unbounded' });
    const folder = NxWorkspace.relativize(workspaceRoot, dirname(PROJECT));
    const contained = editable && NxWorkspace.isContained(folder);
    return yield* Result.fromNullishOr(dotnet, () => 'dotnet absent').pipe(
        Result.filterOrFail(
            () => editable || packaged,
            () => `${NxWorkspace.relativize(workspaceRoot, PACKAGED)} absent`,
        ),
        Result.match({
            onFailure: (reason) => Effect.succeed(Result.fail(reason)),
            onSuccess: Effect.fnUntraced(function* (host) {
                const [analyzer, outside, real] = yield* Effect.all([editable ? publishEditable(workspaceRoot) : Effect.succeed(PACKAGED), editable && !contained ? fs.glob(SOURCES, { root: dirname(PROJECT) }) : Effect.succeed(Array.empty<string>()), Effect.orElseSucceed(fs.realPath(host), () => host)], {
                    concurrency: 'unbounded',
                });
                const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
                const { stdout } = yield* run(['dotnet', analyzer, workspaceRoot], { cwd: workspaceRoot, env: ENVIRONMENT, stdin: Stream.encodeText(Stream.make(files.join('\n'))), within: limit }).pipe(
                    Effect.catchTag('TimeoutError', (error) => new Cause.UnknownError(error, `${error.message}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds`)),
                );
                return Result.succeed({ analyzer, stdout, installed: [real, ...(editable ? [] : [analyzer]), ...owned(outside).map((file) => resolve(dirname(PROJECT), file))], sources: contained ? [posix.join(escapeGlob(folder), SOURCES)] : [] });
            }),
        }),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Analyzer = Object.assign((cwd: string) => FileSystem.FileSystem.use((fs) => fs.exists(PROJECT)).pipe(Effect.flatMap((editable) => (editable ? publishEditable(cwd) : Effect.succeed(PACKAGED)))), { packaged: PACKAGED, settings: SETTINGS, environment: ENVIRONMENT, evaluate });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Analyzer };
