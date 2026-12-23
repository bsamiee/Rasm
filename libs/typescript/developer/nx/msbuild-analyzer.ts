import { hash } from 'node:crypto';
import { basename, dirname, format, join, parse, posix, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { escapeGlob, hashArray, normalizePath } from '@nx/devkit';
import { FileLock, isCI } from '@nx/devkit/internal';
import { run } from '@rasm/process/child/run';
import { Array, Config, Duration, Effect, FileSystem, Function, Option, Result, Schema, Struct } from 'effect';
import { isContainedRelativePath } from 'nx/src/utils/path';
import which from 'which';
import { NxError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const ENVIRONMENT = { DOTNET_EnableDiagnostics_IPC: '0' } as const;
const PACKAGED = fileURLToPath(import.meta.resolve('#/msbuild/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });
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
    return Result.fromNullishOr(host, () => NxError.of({ _tag: 'Missing', expected: 'dotnet' }, 'MSBuild')).pipe(
        Result.flatMap((dotnet) => (editable || packaged ? Result.succeed({ dotnet, editable }) : Result.fail(NxError.of({ _tag: 'Missing', expected: relativize(workspaceRoot, PACKAGED) }, 'MSBuild')))),
    );
});

const launch = Effect.fnUntraced(function* (workspaceRoot: string, { dotnet, editable }: { readonly dotnet: string; readonly editable: boolean }) {
    const fs = yield* FileSystem.FileSystem;
    const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_DOTNET_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
    const artifacts = resolve(workspaceRoot, yield* Config.NonEmptyString('CACHE_DIR').pipe(Config.withDefault('.cache')), parse(PROJECT).name);
    const project = dirname(PROJECT);
    const folder = relativize(workspaceRoot, project);
    const host = yield* fs.realPath(dotnet).pipe(Effect.orElseSucceed(() => dotnet));
    const lockPath = join(dirname(PACKAGED), '.lock');
    const expired = (subject: string) => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(limit)}, NX_DOTNET_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, relativize(workspaceRoot, subject));
    const locked = Effect.uninterruptibleMask((restore) => {
        const lock = new FileLock(lockPath);
        return Effect.sync(() => lock.tryLock()).pipe(
            Effect.tap((taken) => (taken ? Effect.void : restore(Effect.promise(() => lock.waitTimeout(Math.ceil(Duration.toMillis(limit))))).pipe(Effect.filterOrFail(Function.identity, () => expired(lockPath))))),
            Effect.repeat({ until: (taken) => taken }),
            Effect.andThen(Effect.addFinalizer(() => Effect.sync(() => lock.unlock()))),
        );
    });
    const runtime = yield* Effect.cached(
        editable
            ? Effect.gen(function* () {
                  const published = join(artifacts, 'tools');
                  yield* fs.makeDirectory(published, { recursive: true });
                  yield* fs.makeDirectory(dirname(lockPath), { recursive: true });
                  const staged = yield* fs.makeTempDirectoryScoped({ directory: published });
                  yield* locked;
                  const { subject, stdout, stderr } = yield* run([dotnet, 'publish', PROJECT, '--artifacts-path', artifacts, '--output', staged, '-property:RunAnalyzers=false'], { cwd: project, env: ENVIRONMENT });
                  const entry = basename(PACKAGED);
                  yield* fs.access(join(staged, entry)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => NxError.of({ _tag: 'Missing', expected: entry }, subject, `${stdout}${stderr}`)));
                  const files = yield* fs.glob('**/*', { root: staged });
                  const fingerprints = yield* Effect.forEach(
                      files.toSorted(),
                      (file) => {
                          const path = join(staged, file);
                          return fs.stat(path).pipe(Effect.flatMap(({ type }) => (type === 'File' ? fs.readFile(path).pipe(Effect.map((bytes) => [file, hash('sha256', bytes)])) : Effect.succeed(Array.empty<string>()))));
                      },
                      { concurrency: 'unbounded' },
                  );
                  const directory = join(published, hashArray(fingerprints.flat()));
                  const binary = join(directory, entry);
                  yield* (yield* fs.exists(binary)) ? Effect.void : fs.rename(staged, directory);
                  return binary;
              }).pipe(Effect.scoped)
            : Effect.succeed(PACKAGED),
    );
    const identity =
        editable && isContainedRelativePath(folder) ? { sources: [posix.join(escapeGlob(folder), SOURCES)], installed: [host] } : { sources: Array.empty<string>(), installed: [host, ...(editable ? (yield* fs.glob([SOURCES, '!{bin,obj,dist}/**'], { root: project })).map((file) => join(project, file)) : [PACKAGED])] };
    return {
        execute: (args: readonly string[], options: Parameters<typeof run>[1]) =>
            runtime.pipe(
                Effect.flatMap((binary) => run([dotnet, binary, ...args], { env: ENVIRONMENT, ...options }).pipe(Effect.map((result) => ({ ...result, binary })))),
                Effect.timeoutOrElse({ duration: limit, orElse: () => expired(PACKAGED) }),
            ),
        identity,
    };
});

const MsbuildAnalyzer = {
    environment: ENVIRONMENT,
    packaged: PACKAGED,
    variables: Struct.keys(Limits.fields),
    maxCpuCount: Config.schema(Limits).pipe(Config.option, Config.map(Option.flatMap(Struct.get('NX_DOTNET_MAX_CPU_COUNT')))),
    locate,
    launch,
    results: Effect.fnUntraced(function* (workspaceRoot: string) {
        const found = yield* locate(workspaceRoot).pipe(Effect.flatMap(Effect.fromResult));
        const { execute } = yield* launch(workspaceRoot, found);
        return (log: string) => execute(['results', workspaceRoot, log], { cwd: workspaceRoot }).pipe(Effect.flatMap(({ stdout }) => decodeOutcomes(stdout)), Effect.catchTag('SchemaError', NxError.from({ _tag: 'Undecodable', files: [log] }, log)));
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MsbuildAnalyzer };
