import { dirname, format, join, parse, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Config, Effect, FileSystem, Option, Result, Schema, String, Struct } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { isContainedRelativePath } from 'nx/src/utils/path';
import which from 'which';
import { NxError } from '#/errors';
import { Runtime } from '#/runtime';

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
    return Result.fromNullishOr(host, () => NxError.of({ _tag: 'Missing', expected: 'dotnet' }, 'MSBuild')).pipe(
        Result.filterOrFail(
            () => editable || packaged,
            () => NxError.of({ _tag: 'Missing', expected: relativize(workspaceRoot, PACKAGED) }, 'MSBuild'),
        ),
        Result.map((dotnet) => ({
            dotnet,
            identity: editable ? { sources: [posix.join(escapeGlob(folder), '{*.csproj,**/*.cs,packages.lock.json}')], installed: [] } : { sources: [], installed: [PACKAGED] },
            binary: editable
                ? Effect.gen(function* () {
                      const artifacts = join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'msbuild');
                      yield* Runtime.hold(join(artifacts, `${parse(PROJECT).name}.lock`));
                      const { stdout } = yield* run([dotnet, 'build', PROJECT, '--artifacts-path', artifacts, '-property:RunAnalyzers=false', '-target:Build', '-getProperty:TargetPath'], { cwd: dirname(PROJECT), env: ENVIRONMENT });
                      return String.trim(stdout);
                  }).pipe(Effect.scoped)
                : Effect.succeed(PACKAGED),
        })),
    );
});

const MsbuildAnalyzer = {
    environment: ENVIRONMENT,
    packaged: PACKAGED,
    variables: Struct.keys(Limits.fields),
    maxCpuCount: Config.schema(Limits).pipe(Config.option, Config.map(Option.flatMap(Struct.get('NX_DOTNET_MAX_CPU_COUNT')))),
    locate,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MsbuildAnalyzer };
