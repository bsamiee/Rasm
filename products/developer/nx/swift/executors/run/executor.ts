import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Duration, Effect, FileSystem, Option, Schema, Sink, Stdio, Stream, String, Struct, UndefinedOr } from 'effect';
import { runDeveloperTool } from '#/run-developer-tool';
import { runTests } from '#/run-tests';

// --- [VALUES] --------------------------------------------------------------------------

const COMPILER_INVOCATION = /swiftc(?= ).* -module-name .* @(?<list>(?:\\.|[^\s\\])+\.SwiftFileList)/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Invocation = Schema.String.pipe(Schema.NonEmptyArray);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readInvocations = Effect.fnUntraced(function* (...logs: readonly string[]) {
    const texts = yield* Effect.forEach(logs, NxWorkspace.readOptional);
    const lines = texts.toReversed().flatMap((text) => Option.getOrElse(text, () => '').split('\n'));
    const newest = new Map(lines.flatMap((line) => Array.fromNullishOr(COMPILER_INVOCATION.exec(line)?.groups?.['list']).map((list) => [list.replaceAll(/\\(?=.)/gv, ''), line] as const)));
    const records = yield* Effect.forEach(
        newest,
        ([list, line]) =>
            Effect.map(NxWorkspace.readOptional(list), (text) => ({
                line,
                sources: Option.getOrElse(text, () => '')
                    .split('\n')
                    .filter(String.isNonEmpty),
            })),
        { concurrency: 'unbounded' },
    );
    return records.filter(({ sources }) => sources.length > 0);
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const runExecutor = executor(
    Schema.Struct({
        commands: Schema.Array(Invocation).annotate({ description: 'Invocations as argument lists, run in order up to the first failure' }),
        checks: executor.withDefault(Schema.Array(Invocation), [], 'Invocations run in order after successful commands, collecting all failures'),
        timeLimit: Schema.Finite.pipe(Schema.optionalKey).annotate({ description: 'Seconds after which a check still running ends with the processes it started' }),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each check by index, replaced by each run' }),
        stage: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Folder Xcode leaves unwatched, on the volume of the results paths, where xcodebuild writes each result bundle before it moves to its results path, the folder of that path when absent' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        compilerLog: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Workspace-relative file holding the newest Swift compiler invocation of each source the commands of every task naming it compiled' }),
        refresh: Schema.Struct({ folders: Schema.Array(Schema.String), commands: Schema.Array(Invocation).pipe(Schema.optionalKey) })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'Folders of the modules the Swift sources of the checks read, and invocations run to refresh compilerLog when it lacks a checked source or a source it lists below folders changed after it' }),
        outputs: executor.outputs,
    }).annotate({ description: 'Runs prerequisites in order without NX_ variables and with git status.branch off, collecting all failures across independent tests and checks' }),
    function* ({ commands, checks, timeLimit, results = [], stage, sdk, compilerLog, refresh, __unparsed__ }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const terminal = (yield* Stdio.Stdio).stdout({ endOnDone: false });
        const read = (argv: Array.NonEmptyReadonlyArray<string>) => Effect.map(runDeveloperTool(argv, { cwd: root }), ({ stdout }) => stdout.trim());
        const clangFlags = sdk === undefined ? [] : ['--', '-isysroot', yield* read(['xcrun', '--sdk', sdk, '--show-sdk-path']), '-resource-dir', yield* read(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'])];
        const program = commands[0]?.[0] ?? checks[0]?.[0];
        const products = (rows: typeof commands, action: string) => new Set(rows.filter((argv) => argv.includes(action)).flatMap((argv) => argv.filter((_, index) => argv[index - 1] === '-testProductsPath').map((path) => resolve(root, path))));
        const paired = products(commands, 'build-for-testing').intersection(products(checks, 'test-without-building'));
        const staged = new Map(yield* Effect.forEach(paired, (path) => Effect.map(fs.makeTempDirectoryScoped({ prefix: 'swift-products-' }), (folder) => [path, join(folder, basename(path))] as const)));
        const invoke = (argv: Array.NonEmptyReadonlyArray<string>, { added = [], ...options }: { readonly added?: readonly string[] } & Pick<NonNullable<Parameters<typeof runDeveloperTool>[1]>, 'stdout' | 'timeout'> = {}) => {
            const words: Array.NonEmptyReadonlyArray<string> = argv[0] === 'clang-tidy-cache' && __unparsed__.length > 0 ? ['clang-tidy', ...argv.slice(2)] : argv;
            const command = Array.map(words, (word, index) => (words[index - 1] === '-testProductsPath' ? (staged.get(resolve(root, word)) ?? word) : word));
            const run = command.includes('test-without-building') ? runTests : runDeveloperTool;
            return run([...command, ...(argv.includes('--') ? clangFlags.slice(1) : clangFlags), ...(argv[0] === program ? __unparsed__ : []), ...added], { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit', ...options });
        };
        const invocations = UndefinedOr.map(compilerLog, (log) => resolve(root, log));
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
            const edits = yield* Effect.forEach(
                compiledSources.filter((source) => folders.some((folder) => NxWorkspace.isContained(relative(folder, source)))),
                modificationTime,
                { concurrency: 'unbounded' },
            );
            const current = Array.difference(requiredSources, compiledSources).length === 0 && edits.every((editTime) => Option.isSome(editTime) && Option.exists(modifiedAt, (date) => editTime.value <= date));
            return current ? Option.some(compiledSources) : Option.none();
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
            const records = yield* Effect.filter(
                yield* readInvocations(outputLog, log),
                (record) =>
                    Effect.map(
                        Effect.forEach(record.sources, (source) => fs.exists(source)),
                        (present) => present.length > 0 && present.every(Boolean),
                    ),
                { concurrency: 'unbounded' },
            );
            yield* fs.writeFileString(mergedLog, records.map(({ line }) => `${line}\n`).join(''));
            yield* fs.rename(mergedLog, log);
            yield* compilation;
            return records.flatMap(Struct.get('sources'));
        }, Effect.scoped);
        const withLock = <A, E, R>(path: string, body: Effect.Effect<A, E, R>) => fs.makeDirectory(dirname(path), { recursive: true }).pipe(Effect.andThen(NxRuntime.lock(`${path}.lock`)), Effect.andThen(body), Effect.scoped);
        const refreshCommands = refresh?.commands ?? commands;
        const refreshLog = Effect.fnUntraced(function* (log: string) {
            const unlessCurrent = <E, R>(update: Effect.Effect<readonly string[], E, R>) => Effect.flatMap(readCurrent(log), Option.match({ onSome: (current) => Effect.succeed(current), onNone: () => update }));
            const compiledSources = yield* commands.length > 0 ? withLock(log, writeLog(log, commands)) : unlessCurrent(withLock(log, unlessCurrent(writeLog(log, refreshCommands))));
            const rebuild = Effect.gen(function* () {
                const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'swift-analysis-' });
                const temporaryLog = join(scratch, basename(log));
                const full = yield* writeLog(
                    temporaryLog,
                    refreshCommands.map((argv) => Array.map(argv, (word, index) => (argv[index - 1] === '-derivedDataPath' ? join(scratch, 'DerivedData') : word))),
                );
                const missing = Array.difference(requiredSources, full);
                return yield* missing.length === 0 ? Effect.succeed(temporaryLog) : NxError.of({ _tag: 'Missing', expected: 'a Swift compiler invocation of each source', searched: missing }, log);
            });
            return yield* Array.difference(requiredSources, compiledSources).length === 0 ? Effect.succeed(log) : rebuild;
        });
        const analyzedLog = yield* invocations === undefined
            ? Effect.as(
                  Effect.forEach(commands, (argv) => invoke(argv), { discard: true }),
                  undefined,
              )
            : refreshLog(invocations);
        const bundles = yield* Effect.forEach(results, (path, index) => {
            const destination = resolve(root, path);
            const staging = resolve(root, stage ?? dirname(destination));
            return Effect.forEach([dirname(destination), staging], (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true }).pipe(
                Effect.andThen(fs.makeTempDirectoryScoped({ directory: staging })),
                Effect.map((folder) => [join(folder, `${index}.xcresult`), destination] as const),
            );
        });
        yield* Effect.validate(
            checks,
            (argv, index) =>
                invoke(
                    Array.map(argv, (word) => (word === compilerLog ? (analyzedLog ?? word) : (sources.get(word) ?? word))),
                    { added: bundles.slice(index, index + 1).flatMap(([stagedBundle]) => ['-resultBundlePath', stagedBundle]), timeout: UndefinedOr.map(timeLimit, Duration.seconds) },
                ),
            { discard: true },
        ).pipe(
            Effect.mapError((errors) => errors.flat()),
            Effect.ensuring(
                Effect.filter(bundles, ([stagedBundle]) => fs.exists(stagedBundle)).pipe(
                    Effect.flatMap((writtenBundles) => (Array.isReadonlyArrayNonEmpty(writtenBundles) ? install(writtenBundles) : Effect.void)),
                    Effect.orDie,
                ),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runExecutor };
