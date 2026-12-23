import { userInfo } from 'node:os';
import { basename, dirname, format, join, parse, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray, normalizePath } from '@nx/devkit';
import { isCI, workspaceRootInner } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Config, DateTime, Duration, Effect, FileSystem, Option, Result, Schema, Struct } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import which from 'which';
import { NxError } from '#/errors';
import { Runtime } from '#/runtime';

// --- [VALUES] --------------------------------------------------------------------------

const ENVIRONMENT = { DOTNET_CLI_USE_MSBUILD_SERVER: '0', DOTNET_EnableDiagnostics_IPC: '0' } as const;
const OPTIONS = ['-property:RunAnalyzers=false', '-property:MSBuildEnableWorkloadResolver=false'];
const PACKAGED = fileURLToPath(import.meta.resolve('#/msbuild/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });
const KEPT = Duration.days(7);
const NUGET_CONFIGS = ['nuget.config', 'NuGet.config', 'NuGet.Config'];
const SOURCES = '{*.csproj,**/*.cs,packages.lock.json}';

// --- [TYPES] ---------------------------------------------------------------------------

const Limits = Schema.Struct({ NX_DOTNET_MAX_CPU_COUNT: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))) });
const Outcomes = Schema.fromJsonString(Schema.Struct({ projects: Schema.Record(Schema.String, Schema.Struct({ success: Schema.Boolean, terminalOutput: Schema.String, startTime: Schema.Finite, endTime: Schema.Finite })), batchErrors: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeOutcomes = Schema.decodeEffect(Outcomes);
const relativize = (workspaceRoot: string, at: string) => normalizePath(relative(workspaceRoot, at));

const locate = Effect.fnUntraced(function* (workspaceRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    const [host, packaged, editable] = yield* Effect.all([Effect.promise(() => which('dotnet', { nothrow: true })), fs.exists(PACKAGED), fs.exists(PROJECT)], { concurrency: 'unbounded' });
    return Result.fromNullishOr(host, () => NxError.of({ _tag: 'Missing', expected: 'dotnet' }, 'MSBuild')).pipe(Result.flatMap((dotnet) => (editable || packaged ? Result.succeed({ dotnet, editable }) : Result.fail(NxError.of({ _tag: 'Missing', expected: relativize(workspaceRoot, PACKAGED) }, 'MSBuild')))));
});

const launch = Effect.fnUntraced(function* (workspaceRoot: string, { dotnet, editable }: { readonly dotnet: string; readonly editable: boolean }) {
    const fs = yield* FileSystem.FileSystem;
    const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
    const project = dirname(PROJECT);
    const folder = relativize(workspaceRoot, project);
    const host = yield* fs.realPath(dotnet).pipe(Effect.orElseSucceed(() => dotnet));
    const sources = editable ? (yield* fs.glob([SOURCES, '!{bin,obj,dist}/**'], { root: project })).toSorted().map((file) => join(project, file)) : [];
    const spawned = { cwd: project, env: ENVIRONMENT };
    const published = Effect.gen(function* () {
        const checkout = workspaceRootInner(project, project);
        const { stdout: definition } = yield* run([dotnet, 'msbuild', PROJECT, '-preprocess', '-property:ImportProjectExtensionProps=false', '-property:ImportProjectExtensionTargets=false', ...OPTIONS], spawned);
        const read = yield* Effect.forEach(
            [
                ...sources,
                ...Array.unfold(
                    Option.some(project),
                    Option.map((at) => [at, Option.liftPredicate(dirname(at), (parent) => parent !== at)] as const),
                ).flatMap((at) => NUGET_CONFIGS.map((name) => join(at, name))),
            ],
            (file) =>
                fs.readFileString(file).pipe(
                    Effect.map((text) => Option.some([relativize(checkout, file), text] as const)),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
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
        yield* Runtime.hold(`${directory}.lock`).pipe(Effect.andThen(Effect.when(publish, absent)), Effect.scoped, Effect.when(absent));
        const used = yield* DateTime.now.pipe(Effect.map(DateTime.toDateUtc));
        yield* fs.utimes(directory, used, used).pipe(Effect.ignore);
        return binary;
    });
    const runtime = yield* Effect.cached(editable ? published : Effect.succeed(PACKAGED));
    return {
        execute: (args: readonly string[], options: Parameters<typeof run>[1]) =>
            runtime.pipe(
                Effect.flatMap((binary) => run([dotnet, binary, ...args], { env: ENVIRONMENT, ...options }).pipe(Effect.map((result) => ({ ...result, binary })))),
                Effect.timeoutOrElse({ duration: limit, orElse: () => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, relativize(workspaceRoot, PACKAGED)) }),
            ),
        identity: editable && isContainedRelativePath(folder) ? { sources: [posix.join(escapeGlob(folder), SOURCES)], installed: [host] } : { sources: Array.empty<string>(), installed: [host, ...sources] },
    };
});

const MsbuildAnalyzer = {
    environment: ENVIRONMENT,
    nugetConfigs: NUGET_CONFIGS,
    packaged: PACKAGED,
    variables: Struct.keys(Limits.fields),
    maxCpuCount: Config.schema(Limits).pipe(Config.option, Config.map(Option.flatMap(Struct.get('NX_DOTNET_MAX_CPU_COUNT')))),
    locate,
    launch,
    results: Effect.fnUntraced(function* (workspaceRoot: string) {
        const found = yield* locate(workspaceRoot).pipe(Effect.flatMap(Effect.fromResult));
        const { execute } = yield* launch(workspaceRoot, found);
        return (log: string) => execute(['results', workspaceRoot, log], { cwd: workspaceRoot }).pipe(Effect.flatMap(({ stdout }) => decodeOutcomes(stdout)));
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MsbuildAnalyzer };
