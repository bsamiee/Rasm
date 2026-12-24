import { basename, dirname, format, join, parse, posix, relative } from 'node:path';
import { arch, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray, normalizePath } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Boolean, Config, Effect, FileSystem, Option, Result, Schema, Struct } from 'effect';
import { sharedDataDirectory } from 'nx/src/utils/cache-directory';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { hashWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { NxError } from '#/errors';
import { Runtime } from '#/runtime';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const ENVIRONMENT = { DOTNET_CLI_USE_MSBUILD_SERVER: '0', DOTNET_EnableDiagnostics_IPC: '0' } as const;
const PACKAGED = fileURLToPath(import.meta.resolve('#/msbuild/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });

// --- [TYPES] ---------------------------------------------------------------------------

const Limits = Schema.Struct({ NX_DOTNET_MAX_CPU_COUNT: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const relativize = (workspaceRoot: string, at: string) => normalizePath(relative(workspaceRoot, at));

const locate = Effect.fnUntraced(function* (workspaceRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    const folder = relativize(workspaceRoot, dirname(PROJECT));
    const [host, packaged, source] = yield* Effect.all([Effect.promise(() => which('dotnet', { nothrow: true })), fs.exists(PACKAGED), fs.exists(PROJECT)], { concurrency: 'unbounded' });
    const editable = source && isContainedRelativePath(folder);
    const sources = editable
        ? [posix.join(escapeGlob(folder), '{*.csproj,**/*.cs,packages.lock.json}'), ...NxWorkspace.ancestorsOrSelf(folder).map((at) => posix.join(escapeGlob(at), '{*.props,*.targets,global.json,nuget.config,NuGet.config,NuGet.Config}')), '.config/dotnet/*.{props,targets,globalconfig}', '**/buildTransitive/*.targets']
        : [];
    return Result.fromNullishOr(host, () => NxError.of({ _tag: 'Missing', expected: 'dotnet' }, 'MSBuild')).pipe(
        Result.filterOrFail(
            () => editable || packaged,
            () => NxError.of({ _tag: 'Missing', expected: relativize(workspaceRoot, PACKAGED) }, 'MSBuild'),
        ),
        Result.map((dotnet) => ({
            dotnet,
            identity: { sources, installed: editable ? [] : [PACKAGED] },
            binary: editable
                ? Effect.gen(function* () {
                      const cwd = dirname(PROJECT);
                      const options = ['-property:RunAnalyzers=false'];
                      const [hostPath, sdk, digest] = yield* Effect.all([fs.realPath(dotnet), run([dotnet, '--version'], { cwd, env: ENVIRONMENT }), Effect.promise(() => hashWithWorkspaceContext(workspaceRoot, sources))], { concurrency: 'unbounded' });
                      const store = join(dirname(sharedDataDirectory(workspaceRoot, 'cache')), parse(PROJECT).name);
                      const directory = join(store, hashArray([hostPath, sdk.stdout.trim(), platform, arch, ...options, digest]));
                      const binary = join(directory, basename(PACKAGED));
                      const missing = Effect.map(fs.exists(binary), Boolean.not);
                      const publish = Effect.gen(function* () {
                          const stage = yield* fs.makeTempDirectoryScoped({ directory: store });
                          const output = join(stage, 'publish');
                          yield* run([dotnet, 'publish', PROJECT, '--artifacts-path', join(stage, 'artifacts'), '--output', output, ...options], { cwd, env: ENVIRONMENT });
                          yield* fs.rename(output, directory);
                      });
                      yield* Runtime.hold(`${directory}.lock`).pipe(Effect.andThen(Effect.when(publish, missing)), Effect.when(missing));
                      return binary;
                  }).pipe(Effect.scoped)
                : Effect.succeed(PACKAGED),
        })),
    );
});

const MsbuildAnalyzer = { environment: ENVIRONMENT, packaged: PACKAGED, variables: Struct.keys(Limits.fields), maxCpuCount: Config.schema(Limits).pipe(Config.option, Config.map(Option.flatMap(Struct.get('NX_DOTNET_MAX_CPU_COUNT')))), locate } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MsbuildAnalyzer };
