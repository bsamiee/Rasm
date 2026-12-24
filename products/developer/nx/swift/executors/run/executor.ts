import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Option, Schema, Sink, Stdio, Stream, String, Struct, UndefinedOr } from 'effect';
import type { ChildProcess } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [VALUES] --------------------------------------------------------------------------

const COMPILER_INVOCATION = /swiftc(?= ).* -module-name .* @(?<list>(?:\\.|[^\s\\])+\.SwiftFileList)/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Invocation = Schema.String.pipe(Schema.NonEmptyArray);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readInvocations = Effect.fnUntraced(function* (...logs: readonly string[]) {
    const texts = yield* Effect.forEach(logs, NxWorkspace.read);
    const lines = texts.flatMap((text) =>
        Option.getOrElse(text, () => '')
            .split('\n')
            .toReversed(),
    );
    const newest = new Map(lines.toReversed().flatMap((line) => Array.fromNullishOr(COMPILER_INVOCATION.exec(line)?.groups?.['list']).map((list) => [list.replaceAll(/\\(?=.)/gv, ''), line] as const)));
    const records = yield* Effect.forEach(
        newest,
        ([list, line]) =>
            Effect.map(NxWorkspace.read(list), (text) => ({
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
        const read = (argv: Array.NonEmptyReadonlyArray<string>) => Effect.map(runSanitized(argv, { cwd: root }), ({ stdout }) => stdout.trim());
        const located = sdk === undefined ? [] : ['--', '-isysroot', yield* read(['xcrun', '--sdk', sdk, '--show-sdk-path']), '-resource-dir', yield* read(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'])];
        const [[program] = []] = [...runs, ...checks];
        const invoke = (argv: Array.NonEmptyReadonlyArray<string>, added: readonly string[] = [], stdout: NonNullable<ChildProcess.CommandOptions['stdout']> = 'inherit') => {
            const cached = argv[0] === 'clang-tidy-cache' && unparsed.length === 0;
            const command = argv[0] === 'clang-tidy-cache' && !cached ? (['clang-tidy', ...argv.slice(2)] as const) : argv;
            return runSanitized([...command, ...(argv.includes('--') ? located.slice(1) : located), ...(argv[0] === program ? unparsed : []), ...added], {
                cwd: root,
                stdin: 'inherit',
                stdout,
                stderr: 'inherit',
                ...(cached && { env: { CTCACHE_STRIP: root, CTCACHE_STRIP_SRC: '1', CTCACHE_HASH_INCLUDED_FILES: '1', CTCACHE_SAVE_OUTPUT: '1' } }),
            });
        };
        const invocations = UndefinedOr.map(log, (at) => resolve(root, at));
        const sources = new Map(
            yield* Effect.forEach(
                record === undefined ? [] : Array.dedupe(checks.flat().filter((word) => extname(word) === '.swift')),
                (source) =>
                    fs.realPath(resolve(root, source)).pipe(
                        Effect.orElseSucceed(() => resolve(root, source)),
                        Effect.map((real) => [source, real] as const),
                    ),
                { concurrency: 'unbounded' },
            ),
        );
        const requested = [...sources.values()];
        const folders = (record?.folders ?? []).map((held) => resolve(root, held));
        const modified = (at: string) => fs.stat(at).pipe(Effect.option, Effect.map(Option.flatMap(Struct.get('mtime'))));
        const readCurrent = Effect.fnUntraced(function* (at: string) {
            const written = yield* modified(at);
            const compiled = Option.isNone(written) ? [] : (yield* readInvocations(at)).flatMap(Struct.get('sources'));
            const edits = yield* Effect.forEach(
                compiled.filter((source) => folders.some((folder) => NxWorkspace.isContained(relative(folder, source)))),
                modified,
                { concurrency: 'unbounded' },
            );
            const current = Array.difference(requested, compiled).length === 0 && edits.every((edited) => Option.isSome(edited) && Option.exists(written, (date) => edited.value <= date));
            return current ? Option.some(compiled) : Option.none();
        });
        const writeLog = Effect.fnUntraced(function* (at: string, round: readonly Array.NonEmptyReadonlyArray<string>[]) {
            const staging = yield* fs.makeTempDirectoryScoped({ directory: dirname(at) });
            const printed = join(staging, 'printed');
            const merged = join(staging, 'merged');
            const teed = fs.sink(printed, { flag: 'a' }).pipe(
                Sink.mapInputEffect((chunk: Uint8Array) => Stream.run(Stream.succeed(chunk), terminal).pipe(Effect.as(chunk))),
                Sink.as(new Uint8Array()),
            );
            const compiled = yield* Effect.exit(Effect.forEach(round, (argv) => invoke(argv, [], teed), { discard: true }));
            const records = yield* Effect.filter(
                yield* readInvocations(printed, at),
                ({ sources: held }) =>
                    Effect.map(
                        Effect.forEach(held, (source) => fs.exists(source)),
                        (present) => present.length > 0 && present.every(Boolean),
                    ),
                { concurrency: 'unbounded' },
            );
            yield* fs.writeFileString(merged, records.map(({ line }) => `${line}\n`).join(''));
            yield* fs.rename(merged, at);
            yield* compiled;
            return records.flatMap(Struct.get('sources'));
        }, Effect.scoped);
        const locked = <A, E, R>(at: string, body: Effect.Effect<A, E, R>) => fs.makeDirectory(dirname(at), { recursive: true }).pipe(Effect.andThen(Runtime.hold(`${at}.lock`)), Effect.andThen(body), Effect.scoped);
        const refresh = record?.runs ?? runs;
        const refreshed = Effect.fnUntraced(function* (at: string) {
            const update = Effect.flatMap(readCurrent(at), Option.match({ onSome: (held) => Effect.succeed(held), onNone: () => writeLog(at, refresh) }));
            const compiled = yield* runs.length > 0 ? locked(at, writeLog(at, runs)) : Effect.flatMap(readCurrent(at), Option.match({ onSome: (held) => Effect.succeed(held), onNone: () => locked(at, update) }));
            const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'swift-analysis-' });
            const captured = join(scratch, basename(at));
            const complete = Array.difference(requested, compiled).length === 0;
            const full = complete
                ? compiled
                : yield* writeLog(
                      captured,
                      refresh.map((argv) => Array.map(argv, (word, index) => (argv[index - 1] === '-derivedDataPath' ? join(scratch, 'DerivedData') : word))),
                  );
            const missing = Array.difference(requested, full);
            yield* missing.length === 0 ? Effect.void : NxError.of({ _tag: 'Missing', expected: 'a Swift compiler invocation of each source', searched: missing }, at);
            return complete ? at : captured;
        });
        const compilerLog = yield* invocations === undefined
            ? Effect.as(
                  Effect.forEach(runs, (argv) => invoke(argv), { discard: true }),
                  undefined,
              )
            : refreshed(invocations);
        const bundles = yield* Effect.forEach(results, (at, index) => {
            const kept = resolve(root, at);
            const staging = resolve(root, stage ?? dirname(kept));
            return Effect.forEach([dirname(kept), staging], (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true }).pipe(
                Effect.andThen(fs.makeTempDirectoryScoped({ directory: staging })),
                Effect.map((scoped) => [join(scoped, `${index}.xcresult`), kept] as const),
            );
        });
        yield* Effect.validate(
            checks,
            (argv, index) =>
                invoke(
                    Array.map(argv, (word) => (word === log ? (compilerLog ?? word) : (sources.get(word) ?? word))),
                    bundles.slice(index, index + 1).flatMap(([written]) => ['-resultBundlePath', written]),
                ),
            { discard: true },
        ).pipe(
            Effect.mapError((errors) => errors.flat()),
            Effect.ensuring(
                Effect.filter(bundles, ([written]) => fs.exists(written)).pipe(
                    Effect.flatMap((made) => (Array.isReadonlyArrayNonEmpty(made) ? install(made) : Effect.void)),
                    Effect.orDie,
                ),
            ),
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
