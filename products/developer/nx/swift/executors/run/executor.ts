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

// --- [TYPES] ---------------------------------------------------------------------------

const Invocation = Schema.String.pipe(Schema.NonEmptyArray);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRecords = Schema.Struct({ line: Schema.String, sources: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.fromJsonString, Schema.decodeEffect);
const readInvocations = (...logs: readonly string[]) => runSanitized(['swiftlint', 'compiler-logs', ...logs]).pipe(Effect.flatMap(({ stdout }) => decodeRecords(stdout)));

const listChanged = Effect.fnUntraced(function* (sources: readonly string[], since = Number.POSITIVE_INFINITY) {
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
        const isolatedProducts = hasOverrides && !unparsed.includes('-testProductsPath') && runs.some((argv) => argv.includes('build-for-testing') && argv.includes('-testProductsPath')) ? yield* fs.makeTempDirectoryScoped({ prefix: 'xctestproducts-' }) : undefined;
        const derivedSuffix = hasOverrides && !unparsed.includes('-derivedDataPath') ? hash('sha256', unparsed.join('\0')).slice(0, 12) : undefined;
        const rewriteXcode = (argv: Array.NonEmptyReadonlyArray<string>): Array.NonEmptyReadonlyArray<string> => {
            const withProducts = isolatedProducts === undefined ? argv : rewriteFlag(argv, '-testProductsPath', (at) => join(isolatedProducts, basename(at)));
            return derivedSuffix === undefined ? withProducts : rewriteFlag(withProducts, '-derivedDataPath', (at) => `${at}-${derivedSuffix}`);
        };
        const effectiveRuns = runs.map(rewriteXcode);
        const effectiveChecks = checks.map(rewriteXcode);
        const overriddenLog = hasOverrides && record !== undefined && runs.length > 0 ? yield* fs.makeTempDirectoryScoped() : undefined;
        const invocations = hasOverrides && record === undefined ? undefined : UndefinedOr.map(log, (at) => (overriddenLog === undefined ? resolve(root, at) : join(overriddenLog, basename(at))));
        const bundles = yield* Effect.forEach(results, (at, index) => {
            const kept = resolve(root, at);
            const staging = resolve(root, stage ?? dirname(kept));
            return Effect.forEach(Array.dedupe([dirname(kept), staging]), (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true }).pipe(
                Effect.andThen(fs.makeTempDirectoryScoped({ directory: staging })),
                Effect.map((scoped) => ({ written: join(scoped, `${index}.xcresult`), kept })),
            );
        });
        const hasTidy = sdk !== undefined && [...effectiveRuns, ...effectiveChecks].some(([program]) => basename(program) === 'clang-tidy');
        const sdkFlags = hasTidy
            ? (yield* Effect.all([Effect.map(runSanitized(['xcrun', '--sdk', sdk, '--show-sdk-path'], { cwd: root }), ({ stdout }) => ['-isysroot', stdout.trim()]), Effect.map(runSanitized(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'], { cwd: root }), ({ stdout }) => ['-resource-dir', stdout.trim()])], {
                  concurrency: 'unbounded',
              })).flat()
            : [];
        const invoke = ([program, ...args]: Array.NonEmptyReadonlyArray<string>, extra: readonly string[] = [], stdout: NonNullable<ChildProcess.CommandOptions['stdout']> = 'inherit') => {
            const tidy = basename(program) === 'clang-tidy';
            const cached = tidy && !hasOverrides && !args.includes('--fix');
            const compilerFlags = tidy && sdkFlags.length > 0 ? [...(args.includes('--') ? [] : ['--']), ...sdkFlags] : [];
            const words = runs.length === 0 && record !== undefined && program === 'xcodebuild' ? [] : unparsed;
            const command: Array.NonEmptyReadonlyArray<string> = cached ? ['clang-tidy-cache', program] : [program];
            return runSanitized([...command, ...args, ...compilerFlags, ...words, ...extra], { cwd: root, stdin: 'inherit', stdout, stderr: 'inherit', ...(cached && { env: { CTCACHE_STRIP: root, CTCACHE_STRIP_SRC: '1', CTCACHE_HASH_INCLUDED_FILES: '1', CTCACHE_SAVE_OUTPUT: '1' } }) });
        };
        const located = new Map((record === undefined ? [] : effectiveChecks.flat().filter((word) => extname(word) === '.swift')).map((source) => [source, resolve(root, source)]));
        const compile = Effect.fnUntraced(function* (at: string, round: readonly Array.NonEmptyReadonlyArray<string>[]) {
            const folder = dirname(at);
            yield* fs.makeDirectory(folder, { recursive: true });
            yield* Runtime.hold(`${at}.lock`);
            const staging = yield* fs.makeTempDirectoryScoped({ directory: folder });
            const printed = join(staging, 'printed');
            const merged = join(staging, 'merged');
            const teed = fs.sink(printed, { flag: 'a' }).pipe(
                Sink.mapInputEffect((chunk: Uint8Array) => Stream.run(Stream.succeed(chunk), terminal).pipe(Effect.as(chunk))),
                Sink.as(new Uint8Array()),
            );
            yield* Effect.forEach(round, (argv) => invoke(argv, [], teed), { discard: true });
            const records = yield* readInvocations(at, printed).pipe(Effect.flatMap(Effect.filter(({ sources }) => Effect.map(listChanged(sources), (gone) => sources.length > 0 && gone.length === 0))));
            yield* fs.writeFileString(merged, records.map(({ line }) => `${line}\n`).join(''));
            yield* fs.rename(merged, at);
            return records.flatMap(Struct.get('sources'));
        }, Effect.scoped);
        const analysis = yield* UndefinedOr.match(invocations, {
            onUndefined: () => Effect.forEach(effectiveRuns, (argv) => invoke(argv), { discard: true }).pipe(Effect.as(undefined)),
            onDefined: Effect.fnUntraced(function* (at) {
                const compiled = yield* effectiveRuns.length > 0 ? compile(at, effectiveRuns) : Effect.map(readInvocations(at), Array.flatMap(Struct.get('sources')));
                const refresh = record?.runs ?? effectiveRuns;
                const requested = [...located.values()];
                const sources = compiled.filter((source) => record?.folders.some((held) => NxWorkspace.isContained(relative(resolve(root, held), source))) === true);
                const written = Option.flatMap(yield* Effect.option(fs.stat(at)), ({ mtime }) => Option.map(mtime, (date) => date.getTime()));
                const stale = yield* listChanged(sources, Option.getOrUndefined(written));
                const current = yield* effectiveRuns.length === 0 && refresh.length > 0 && (stale.length > 0 || Array.difference(requested, compiled).length > 0) ? compile(at, refresh) : Effect.succeed(compiled);
                return yield* Array.difference(requested, current).length === 0
                    ? Effect.succeed(at)
                    : Effect.gen(function* () {
                          const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'swift-analysis-' });
                          const captured = join(scratch, basename(at));
                          const full = yield* compile(
                              captured,
                              refresh.map((argv) => rewriteFlag(argv, '-derivedDataPath', () => join(scratch, 'DerivedData'))),
                          );
                          const missing = Array.difference(requested, full);
                          return yield* missing.length === 0 ? Effect.succeed(captured) : NxError.of({ _tag: 'Missing', expected: 'a Swift compiler invocation of each source', searched: missing }, at);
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
                Effect.filter(bundles, ({ written }) => fs.exists(written)).pipe(
                    Effect.flatMap((made) => install(made.map(({ written, kept }) => [written, kept]))),
                    Effect.orDie,
                ),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
