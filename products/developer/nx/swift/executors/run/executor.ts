import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Boolean, Duration, Effect, FileSystem, Option, Record, Schema, Sink, Stdio, Stream, String, Struct, UndefinedOr } from 'effect';
import { runDeveloperTool } from '#/run-developer-tool';
import { runTests } from '#/run-tests';
import { XcodeTestPlan } from '#/test-plan';

// --- [VALUES] --------------------------------------------------------------------------

const COMPILER_INVOCATION = /swiftc(?= ).* -module-name .* @(?<list>(?:\\.|[^\s\\])+\.SwiftFileList)/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Invocation = Schema.String.pipe(Schema.NonEmptyArray);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readInvocations = Effect.fnUntraced(function* (log: string, printed?: string) {
    const readLines = (file: string) => Effect.map(NxWorkspace.readOptional(file), (text) => Option.toArray(text).flatMap(String.split('\n')).filter(String.isNonEmpty));
    const fresh = printed === undefined ? [] : (yield* readLines(printed)).toReversed();
    const lines = [...fresh, ...(yield* readLines(log))];
    const newest = Array.groupBy(
        lines.flatMap((line) => Array.fromNullishOr(COMPILER_INVOCATION.exec(line)?.groups?.['list']).map((list) => ({ list: list.replaceAll(/\\(?=.)/gv, ''), line }))),
        Struct.get('list'),
    );
    const records = yield* Effect.forEach(Record.values(newest), ([{ list, line }]) => Effect.map(readLines(list), (sources) => ({ line, sources })), { concurrency: 'unbounded' });
    return records.filter(({ sources }) => sources.length > 0);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const runExecutor = executor(
    Schema.Struct({
        commands: Schema.Array(Invocation).annotate({ description: 'Invocations as argument lists, run in order up to the first failure' }),
        checks: executor.withDefault(Schema.Array(Invocation), [], 'Invocations run in order after successful commands, collecting all failures'),
        timeLimit: Schema.Finite.pipe(Schema.NullOr, Schema.optionalKey).annotate({ description: 'Seconds after which a check ends with its processes. Null clears an inherited deadline' }),
        results: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'One output directory per check in order. Each run replaces the directory with its numbered Xcode result bundles' }),
        artifact: Schema.optionalKey(XcodeTestPlan.Artifact).annotate({ description: 'Dependency output whose directory Xcode passes to the test runner in the named environment variable' }),
        stage: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Unwatched folder where Xcode stages results. Defaults to the parent of each output directory' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        compilerLog: Schema.NonEmptyString.pipe(Schema.NullOr, Schema.optionalKey).annotate({ description: 'Workspace-relative file holding the latest Swift compiler invocation for each source. Null disables an inherited log' }),
        refresh: Schema.Struct({ folders: Schema.Array(Schema.String), commands: Schema.Array(Invocation).pipe(Schema.optionalKey) })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'Folders of the modules the Swift sources of the checks read, and invocations run to refresh compilerLog when it lacks a checked source or a source it lists below folders changed after it' }),
        outputs: executor.outputs,
    }).annotate({ description: 'Runs prerequisites in order without NX_ variables and with git status.branch off, collecting all failures across independent tests and checks' }),
    function* ({ commands, checks, timeLimit, results = [], artifact, stage, sdk, compilerLog, refresh, __unparsed__ }, { root, files }) {
        const fs = yield* FileSystem.FileSystem;
        const terminal = (yield* Stdio.Stdio).stdout({ endOnDone: false });
        const read = (argv: Array.NonEmptyReadonlyArray<string>) => Effect.map(runDeveloperTool(argv, { cwd: root }), ({ stdout }) => stdout.trim());
        const clangFlags = sdk === undefined ? [] : ['--', '-isysroot', yield* read(['xcrun', '--sdk', sdk, '--show-sdk-path']), '-resource-dir', yield* read(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'])];
        const program = commands[0]?.[0] ?? checks[0]?.[0];
        const products = (rows: typeof commands, action: string) => new Set(rows.filter((argv) => argv.includes(action)).flatMap((argv) => argv.filter((_, index) => argv[index - 1] === '-testProductsPath').map((path) => resolve(root, path))));
        const paired = products(commands, 'build-for-testing').intersection(products(checks, 'test-without-building'));
        const staged = new Map(yield* Effect.forEach(paired, (path) => Effect.map(fs.makeTempDirectoryScoped({ prefix: 'swift-products-' }), (folder) => [path, join(folder, basename(path))] as const)));
        const invoke = (argv: Array.NonEmptyReadonlyArray<string>, { directory, ...options }: Pick<NonNullable<Parameters<typeof runTests>[1]>, 'directory' | 'env' | 'stdout' | 'timeout'> = {}) => {
            const words: Array.NonEmptyReadonlyArray<string> = argv[0] === 'clang-tidy-cache' && __unparsed__.length > 0 ? ['clang-tidy', ...argv.slice(2)] : argv;
            const [tool, ...args] = Array.map(words, (word, index) => (words[index - 1] === '-testProductsPath' ? (staged.get(resolve(root, word)) ?? word) : word));
            const extra = argv[0] === program ? __unparsed__ : [];
            const execution = { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit', ...options } as const;
            return args.includes('test-without-building')
                ? runTests([tool, ...args], { ...execution, directory, extra })
                : runDeveloperTool([tool, ...(tool === 'clang-tidy' ? [...__unparsed__, ...args] : [...args, ...extra]), ...(args.includes('--') ? clangFlags.slice(1) : clangFlags), ...(directory === undefined ? [] : ['-resultBundlePath', join(directory, '1.xcresult')])], execution);
        };
        const invocations = UndefinedOr.map(compilerLog ?? undefined, (log) => resolve(root, log));
        const timeout = UndefinedOr.map(timeLimit ?? undefined, Duration.seconds);
        const sources = new Map(
            yield* Effect.forEach(
                refresh === undefined ? [] : Array.dedupe(checks.flat().filter((word) => extname(word) === '.swift')),
                (source) =>
                    fs.realPath(resolve(root, source)).pipe(
                        Effect.orElseSucceed(() => resolve(root, source)),
                        Effect.map((real) => [source, real] as const),
                    ),
                { concurrency: 'unbounded' },
            ),
        );
        const requiredSources = [...sources.values()];
        const folders = (refresh?.folders ?? []).map((folder) => resolve(root, folder));
        const modificationTime = (file: string) => fs.stat(file).pipe(Effect.option, Effect.map(Option.flatMap(Struct.get('mtime'))));
        const readCurrent = Effect.fnUntraced(function* (log: string) {
            const modifiedAt = yield* modificationTime(log);
            const compiledSources = Option.isNone(modifiedAt) ? [] : (yield* readInvocations(log)).flatMap(Struct.get('sources'));
            const dependencies = compiledSources.filter((source) => folders.some((folder) => NxWorkspace.isContained(relative(folder, source))));
            const edits = yield* Effect.forEach(log === invocations ? dependencies : [...dependencies, ...Array.fromNullishOr(invocations)], modificationTime, { concurrency: 'unbounded' });
            return Array.difference(requiredSources, compiledSources).length === 0 && edits.every((editTime) => Option.isSome(editTime) && Option.exists(modifiedAt, (date) => editTime.value <= date));
        });
        const writeLog = Effect.fnUntraced(function* (log: string, round: readonly Array.NonEmptyReadonlyArray<string>[]) {
            const staging = yield* fs.makeTempDirectoryScoped({ directory: dirname(log) });
            const outputLog = join(staging, 'printed');
            const mergedLog = join(staging, 'merged');
            const teeSink = fs.sink(outputLog, { flag: 'a' }).pipe(
                Sink.mapInputEffect((chunk: Uint8Array) => Stream.run(Stream.succeed(chunk), terminal).pipe(Effect.as(chunk))),
                Sink.as(new Uint8Array()),
            );
            const compilation = yield* Effect.exit(Effect.forEach(round, (argv) => invoke(argv, { stdout: teeSink }), { discard: true }));
            const records = yield* Effect.filter(yield* readInvocations(log, outputLog), (record) => Effect.map(Effect.forEach(record.sources, fs.exists), Boolean.every), { concurrency: 'unbounded' });
            yield* fs.writeFileString(mergedLog, records.map(({ line }) => `${line}\n`).join(''));
            yield* fs.rename(mergedLog, log);
            yield* compilation;
            return records.flatMap(Struct.get('sources'));
        }, Effect.scoped);
        const refreshLog = (log: string) => {
            const recovery = `${log}.analysis`;
            const refreshCommands = refresh?.commands ?? commands;
            const unlessCurrent = <E, R>(update: Effect.Effect<string, E, R>) => (commands.length > 0 ? update : Effect.flatMap(Effect.findFirst([log, recovery], readCurrent), Option.match({ onSome: Effect.succeed, onNone: () => update })));
            const analyze = Effect.gen(function* () {
                const compiled = yield* writeLog(log, commands.length > 0 ? commands : refreshCommands);
                const rebuild = Effect.gen(function* () {
                    const round = refreshCommands.map((argv) => Array.map(argv, (word, index) => (argv[index - 1] === '-derivedDataPath' ? `${word}-analysis` : word)));
                    const missing = Array.difference(requiredSources, yield* writeLog(recovery, round));
                    return yield* missing.length === 0 ? Effect.succeed(recovery) : NxError.of({ _tag: 'Missing', expected: 'a Swift compiler invocation of each source', searched: missing }, log);
                });
                return yield* Array.difference(requiredSources, compiled).length === 0 ? Effect.succeed(log) : rebuild;
            });
            return unlessCurrent(NxRuntime.lock(`${log}.lock`).pipe(Effect.andThen(unlessCurrent(analyze)), Effect.scoped));
        };
        const directories = yield* Effect.forEach(results, (path) => {
            const destination = resolve(root, path);
            const staging = resolve(root, stage ?? dirname(destination));
            return fs.makeDirectory(staging, { recursive: true }).pipe(
                Effect.andThen(fs.makeTempDirectoryScoped({ directory: staging })),
                Effect.map((folder) => [folder, destination] as const),
            );
        });
        const runChecks = Effect.gen(function* () {
            const prerequisites = Effect.forEach(commands, (argv) => invoke(argv), { discard: true });
            const analyzedLog = yield* invocations === undefined ? Effect.as(prerequisites, undefined) : refreshLog(invocations);
            const env = yield* artifact === undefined
                ? Effect.succeed({})
                : Effect.gen(function* () {
                      const candidates = (yield* files).filter((file) => basename(file) === artifact.output);
                      const path = yield* NxError.single(candidates, artifact.output, artifact.variable);
                      return { [`TEST_RUNNER_${artifact.variable}`]: dirname(resolve(root, path)) };
                  });
            yield* Effect.validate(
                checks,
                (argv, index) =>
                    invoke(
                        Array.map(argv, (word) => (word === compilerLog ? (analyzedLog ?? word) : (sources.get(word) ?? word))),
                        { directory: directories[index]?.[0], env, timeout },
                    ),
                { discard: true },
            ).pipe(Effect.mapError((errors) => errors.flat()));
        });
        yield* Effect.onExit(runChecks, () => (directories.length === 0 ? Effect.void : install(directories)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runExecutor };
