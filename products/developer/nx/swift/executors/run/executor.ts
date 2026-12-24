import { hash } from 'node:crypto';
import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Option, Schema, Sink, Stdio, Stream, Struct, UndefinedOr } from 'effect';
import type { ChildProcess } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [VALUES] --------------------------------------------------------------------------

const NON_BUILD_FLAGS = new Set(['-quiet', '-hideShellScriptEnvironment', '-showBuildTimingSummary', '-retry-tests-on-failure', '-run-tests-until-failure', '-enablePerformanceTestsDiagnostics']);
const NON_BUILD_OPTIONS = new Set([
    '-only-testing',
    '-skip-testing',
    '-only-test-configuration',
    '-skip-test-configuration',
    '-parallel-testing-enabled',
    '-parallel-testing-worker-count',
    '-maximum-concurrent-test-simulator-destinations',
    '-test-iterations',
    '-test-timeouts-enabled',
    '-default-test-execution-time-allowance',
    '-maximum-test-execution-time-allowance',
    '-test-repetition-relaunch-enabled',
    '-resultBundlePath',
    '-resultBundleVersion',
]);

// --- [TYPES] ---------------------------------------------------------------------------

const Invocation = Schema.String.pipe(Schema.NonEmptyArray);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecords = Schema.Struct({ line: Schema.String, sources: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.fromJsonString, Schema.decodeEffect);
const readInvocations = (...logs: readonly string[]) => runSanitized(['swiftlint', 'compiler-logs', ...logs]).pipe(Effect.flatMap(({ stdout }) => decodeRecords(stdout)));

const listChanged = Effect.fnUntraced(function* (sources: readonly string[], since: number) {
    const fs = yield* FileSystem.FileSystem;
    return yield* Effect.filter(
        sources,
        (source) =>
            fs.stat(source).pipe(
                Effect.map(({ mtime }) => Option.exists(mtime, (date) => date.getTime() > since)),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(true)),
            ),
        { concurrency: 'unbounded' },
    );
});

const parseTidy = (argv: Array.NonEmptyReadonlyArray<string>) =>
    Array.matchLeft(argv, {
        onEmpty: () => ({ tidy: false, wrapped: false, direct: argv }),
        onNonEmpty: (program, rest) =>
            basename(program) === 'clang-tidy-cache'
                ? Array.matchLeft(rest, { onEmpty: () => ({ tidy: false, wrapped: false, direct: argv }), onNonEmpty: (inner, tail) => (basename(inner) === 'clang-tidy' ? { tidy: true, wrapped: true, direct: [inner, ...tail] as const } : { tidy: false, wrapped: false, direct: argv }) })
                : { tidy: basename(program) === 'clang-tidy', wrapped: false, direct: argv },
    });

const rewriteFlag = (argv: Array.NonEmptyReadonlyArray<string>, flag: string, rewrite: (value: string) => string): Array.NonEmptyReadonlyArray<string> => Array.map(argv, (word, index) => (index > 0 && argv[index - 1] === flag ? rewrite(word) : word));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const run = executor(
    Schema.Struct({
        runs: Schema.Array(Invocation).annotate({ description: 'Invocations as argument lists, run in order up to the first failure' }),
        checks: executor.defaulted(Schema.Array(Invocation), [], 'Invocations run in order after successful runs, collecting all failures'),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each check by index, replaced by each run' }),
        stage: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Folder Xcode leaves unwatched, on the volume of the results paths, where xcodebuild writes each result bundle before it moves to its results path, the folder of that path when absent' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        log: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Workspace-relative file holding the newest Swift compiler invocation of each source the runs of every task naming it compiled' }),
        record: Schema.Struct({ folders: Schema.Array(Schema.String), runs: Schema.Array(Invocation).pipe(Schema.optionalKey) })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'Folders of the modules the Swift sources of the checks read, and invocations run to refresh log when it lacks a checked source or a source it lists below folders changed after it' }),
        outputs: executor.outputs,
    }).annotate({ description: 'Runs prerequisites in order without NX_ variables and with git status.branch off, collecting all failures across independent tests and checks' }),
    function* ({ runs, checks, results = [], stage, sdk, log, record, __unparsed__: unparsed }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const terminal = (yield* Stdio.Stdio).stdout({ endOnDone: false });
        const hasOverrides = unparsed.length > 0;
        const buildOverrides = unparsed.filter((word, index) => (index === 0 || !NON_BUILD_OPTIONS.has(unparsed[index - 1] ?? '')) && !NON_BUILD_OPTIONS.has(word) && !NON_BUILD_FLAGS.has(word) && !word.startsWith('-only-testing:') && !word.startsWith('-skip-testing:'));
        const hasBuildOverrides = buildOverrides.length > 0;
        const isolatedProducts = hasOverrides && !unparsed.includes('-testProductsPath') && runs.some((argv) => argv.includes('build-for-testing') && argv.includes('-testProductsPath')) ? yield* fs.makeTempDirectoryScoped({ prefix: 'xctestproducts-' }) : undefined;
        const derivedSuffix = hasBuildOverrides && !unparsed.includes('-derivedDataPath') ? hash('sha256', buildOverrides.join('\0')).slice(0, 12) : undefined;
        const rewriteXcode = (argv: Array.NonEmptyReadonlyArray<string>): Array.NonEmptyReadonlyArray<string> => {
            const withProducts = isolatedProducts === undefined ? argv : rewriteFlag(argv, '-testProductsPath', (at) => join(isolatedProducts, basename(at)));
            return derivedSuffix === undefined ? withProducts : rewriteFlag(withProducts, '-derivedDataPath', (at) => `${at}-${derivedSuffix}`);
        };
        const effectiveRuns = runs.map(rewriteXcode);
        const effectiveChecks = checks.map(rewriteXcode);
        const overriddenLog = hasBuildOverrides && record !== undefined && runs.length > 0 ? yield* fs.makeTempDirectoryScoped() : undefined;
        const invocations = hasBuildOverrides && record === undefined ? undefined : UndefinedOr.map(log, (at) => (overriddenLog === undefined ? resolve(root, at) : join(overriddenLog, basename(at))));
        const bundles = yield* Effect.forEach(results, (at, index) => {
            const kept = resolve(root, at);
            const staging = resolve(root, stage ?? dirname(kept));
            return Effect.forEach(Array.dedupe([dirname(kept), staging]), (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true }).pipe(
                Effect.andThen(fs.makeTempDirectoryScoped({ directory: staging })),
                Effect.map((scoped) => ({ written: join(scoped, `${index}.xcresult`), kept })),
            );
        });
        const hasTidy = sdk !== undefined && [...effectiveRuns, ...effectiveChecks].some((argv) => parseTidy(argv).tidy);
        const sdkFlags = hasTidy
            ? (yield* Effect.all([Effect.map(runSanitized(['xcrun', '--sdk', sdk, '--show-sdk-path'], { cwd: root }), ({ stdout }) => ['-isysroot', stdout.trim()]), Effect.map(runSanitized(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'], { cwd: root }), ({ stdout }) => ['-resource-dir', stdout.trim()])], {
                  concurrency: 'unbounded',
              })).flat()
            : [];
        const invoke = (argv: Array.NonEmptyReadonlyArray<string>, extra: readonly string[] = [], stdout: NonNullable<ChildProcess.CommandOptions['stdout']> = 'inherit') => {
            const { tidy, wrapped, direct } = parseTidy(argv);
            const cached = wrapped && !hasOverrides && !argv.includes('--fix');
            const compilerFlags = tidy && sdkFlags.length > 0 ? [...(argv.includes('--') ? [] : ['--']), ...sdkFlags] : [];
            const words = runs.length === 0 && record !== undefined && argv[0] === 'xcodebuild' ? [] : unparsed;
            const command = cached ? argv : direct;
            return runSanitized([...command, ...compilerFlags, ...words, ...extra], { cwd: root, stdin: 'inherit', stdout, stderr: 'inherit', ...(cached && { env: { CTCACHE_STRIP: root, CTCACHE_STRIP_SRC: '1', CTCACHE_HASH_INCLUDED_FILES: '1', CTCACHE_SAVE_OUTPUT: '1' } }) });
        };
        const located = new Map(
            yield* Effect.forEach(
                record === undefined ? [] : Array.dedupe(effectiveChecks.flat().filter((word) => extname(word) === '.swift')),
                (source) => {
                    const resolved = resolve(root, source);
                    return fs.realPath(resolved).pipe(
                        Effect.orElseSucceed(() => resolved),
                        Effect.map((real) => [source, real] as const),
                    );
                },
                { concurrency: 'unbounded' },
            ),
        );
        const folders = (record?.folders ?? []).map((held) => resolve(root, held));
        const inspect = (at: string, requested: readonly string[]) =>
            requested.length === 0
                ? Effect.succeed({ compiled: Array.empty<string>(), stale: false })
                : Effect.option(fs.stat(at)).pipe(
                      Effect.flatMap(
                          Option.match({
                              onNone: () => Effect.succeed({ compiled: Array.empty<string>(), stale: true }),
                              onSome: Effect.fnUntraced(function* ({ mtime }) {
                                  const compiled = (yield* readInvocations(at)).flatMap(Struct.get('sources'));
                                  const stale =
                                      Array.difference(requested, compiled).length > 0 ||
                                      (yield* listChanged(
                                          compiled.filter((source) => folders.some((folder) => NxWorkspace.isContained(relative(folder, source)))),
                                          mtime.pipe(
                                              Option.map((date) => date.getTime()),
                                              Option.getOrElse(() => Number.POSITIVE_INFINITY),
                                          ),
                                      )).length > 0;
                                  return { compiled, stale };
                              }),
                          }),
                      ),
                  );
        const writeLog = Effect.fnUntraced(function* (at: string, round: readonly Array.NonEmptyReadonlyArray<string>[]) {
            const staging = yield* fs.makeTempDirectoryScoped({ directory: dirname(at) });
            const printed = join(staging, 'printed');
            const merged = join(staging, 'merged');
            const teed = fs.sink(printed, { flag: 'a' }).pipe(
                Sink.mapInputEffect((chunk: Uint8Array) => Stream.run(Stream.succeed(chunk), terminal).pipe(Effect.as(chunk))),
                Sink.as(new Uint8Array()),
            );
            yield* Effect.forEach(round, (argv) => invoke(argv, [], teed), { discard: true });
            const raw = yield* readInvocations(...((yield* fs.exists(at)) ? [at, printed] : [printed]));
            const gone = new Set(yield* Effect.filter(Array.dedupe(raw.flatMap(Struct.get('sources'))), (source) => Effect.map(fs.exists(source), (present) => !present), { concurrency: 'unbounded' }));
            const records = raw.filter(({ sources }) => sources.length > 0 && !sources.some((source) => gone.has(source)));
            yield* fs.writeFileString(merged, records.map(({ line }) => `${line}\n`).join(''));
            yield* fs.rename(merged, at);
            return records.flatMap(Struct.get('sources'));
        }, Effect.scoped);
        const withLogLock = <A, E, R>(at: string, body: Effect.Effect<A, E, R>) => fs.makeDirectory(dirname(at), { recursive: true }).pipe(Effect.andThen(Runtime.hold(`${at}.lock`)), Effect.andThen(body), Effect.scoped);
        const analysis = yield* UndefinedOr.match(invocations, {
            onUndefined: () => Effect.forEach(effectiveRuns, (argv) => invoke(argv), { discard: true }).pipe(Effect.as(undefined)),
            onDefined: Effect.fnUntraced(function* (at) {
                const refresh = record?.runs ?? effectiveRuns;
                const requested = [...located.values()];
                const current = yield* effectiveRuns.length > 0
                    ? withLogLock(at, writeLog(at, effectiveRuns))
                    : inspect(at, requested).pipe(Effect.flatMap(({ compiled, stale }) => (!stale || refresh.length === 0 ? Effect.succeed(compiled) : withLogLock(at, inspect(at, requested).pipe(Effect.flatMap((checked) => (checked.stale ? writeLog(at, refresh) : Effect.succeed(checked.compiled))))))));
                return yield* Array.match(Array.difference(requested, current), {
                    onEmpty: () => Effect.succeed(at),
                    onNonEmpty: (unlogged) =>
                        refresh.length === 0
                            ? NxError.of({ _tag: 'Missing', expected: 'a Swift compiler invocation of each source', searched: unlogged }, at)
                            : Effect.gen(function* () {
                                  const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'swift-analysis-' });
                                  const captured = join(scratch, basename(at));
                                  const full = yield* withLogLock(
                                      captured,
                                      writeLog(
                                          captured,
                                          refresh.map((argv) => rewriteFlag(argv, '-derivedDataPath', () => join(scratch, 'DerivedData'))),
                                      ),
                                  );
                                  const missing = Array.difference(requested, full);
                                  return yield* missing.length === 0 ? Effect.succeed(captured) : NxError.of({ _tag: 'Missing', expected: 'a Swift compiler invocation of each source', searched: missing }, at);
                              }),
                });
            }),
        });
        yield* Effect.validate(
            effectiveChecks,
            (argv, index) =>
                invoke(
                    Array.map(argv, (word) => (word === log && analysis !== undefined ? analysis : (located.get(word) ?? word))),
                    bundles.slice(index, index + 1).flatMap(({ written }) => ['-resultBundlePath', written]),
                ),
            { discard: true },
        ).pipe(
            Effect.mapError((errors) => errors.flat()),
            Effect.ensuring(
                bundles.length === 0
                    ? Effect.void
                    : Effect.filter(bundles, ({ written }) => fs.exists(written)).pipe(
                          Effect.flatMap((made) => (Array.isReadonlyArrayNonEmpty(made) ? install(made.map(({ written, kept }) => [written, kept])) : Effect.void)),
                          Effect.orDie,
                      ),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
