import { basename, dirname, join, relative, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Function, Option, Schema, Sink, Stdio, Stream, String, Struct, UndefinedOr } from 'effect';
import type { ChildProcess } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [VALUES] --------------------------------------------------------------------------

const ESCAPED = /\\(?<character>.)/gv;
const INVOCATION = /^.*\bswiftc (?:.*? )?-module-name .*? @(?<list>(?:\\.|\S)+\.SwiftFileList)(?: .*)?$/gmv;

// --- [TYPES] ---------------------------------------------------------------------------

const Invocation = Schema.String.pipe(Schema.NonEmptyArray);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readInvocations = Effect.fnUntraced(function* (...logs: readonly string[]) {
    const texts = yield* Effect.forEach(logs, NxWorkspace.read);
    return yield* Effect.forEach(
        Array.dedupeWith(
            Array.getSomes(texts).flatMap((text) => text.matchAll(INVOCATION).toArray()),
            (one, other) => one.groups?.['list'] === other.groups?.['list'],
        ),
        ({ 0: line, groups }) => Effect.map(NxWorkspace.read((groups?.['list'] ?? '').replaceAll(ESCAPED, '$<character>')), (listed) => ({ line, sources: Option.toArray(listed).flatMap((text) => text.replaceAll(ESCAPED, '$<character>').split('\n').filter(String.isNonEmpty)) })),
        { concurrency: 'unbounded' },
    );
});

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

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const run = executor(
    Schema.Struct({
        runs: Schema.Array(Invocation).annotate({ description: 'Invocations as argument lists, run in order up to the first failure' }),
        checks: executor.defaulted(Schema.Array(Invocation), [], 'Invocations run in order after successful runs, collecting all failures'),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each check by index, replaced by each run' }),
        stage: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Folder Xcode leaves unwatched, on the volume of the results paths, where xcodebuild writes each result bundle before it moves to its results path, the folder of that path when absent' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        log: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Workspace-relative file holding the newest Swift compiler invocation of each source the runs of every task naming it compiled' }),
        recorded: Schema.Struct({ sources: Invocation, folders: Schema.Array(Schema.String), rounds: Invocation.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray) })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'Sources log must hold an invocation for ahead of the checks, which name them by absolute path, folders of the modules those sources read, and rounds of invocations run in turn while log lacks an invocation or a source it lists below folders changed after it' }),
        outputs: executor.outputs,
    }).annotate({ description: 'Runs prerequisites in order without NX_ variables and with git status.branch off, collecting all failures across independent tests and checks' }),
    function* ({ runs, checks, results = [], stage, sdk, log, recorded, __unparsed__: unparsed }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const terminal = (yield* Stdio.Stdio).stdout({ endOnDone: false });
        const invocations = UndefinedOr.map(log, (at) => resolve(root, at));
        const bundles = yield* Effect.forEach(results, (at, index) => {
            const kept = resolve(root, at);
            const staging = resolve(root, stage ?? dirname(kept));
            return Effect.forEach(Array.dedupe([dirname(kept), staging]), (folder) => fs.makeDirectory(folder, { recursive: true }), { discard: true }).pipe(
                Effect.andThen(fs.makeTempDirectoryScoped({ directory: staging })),
                Effect.map((scoped) => ({ written: join(scoped, `${index}.xcresult`), kept })),
            );
        });
        const sdkFlags =
            sdk !== undefined && [...runs, ...checks].some(([program]) => basename(program) === 'clang-tidy')
                ? (yield* Effect.all([Effect.map(runSanitized(['xcrun', '--sdk', sdk, '--show-sdk-path'], { cwd: root }), ({ stdout }) => ['-isysroot', stdout.trim()]), Effect.map(runSanitized(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'], { cwd: root }), ({ stdout }) => ['-resource-dir', stdout.trim()])], {
                      concurrency: 'unbounded',
                  })).flat()
                : [];
        const invoke = ([program, ...args]: Array.NonEmptyReadonlyArray<string>, extra: readonly string[] = [], stdout: NonNullable<ChildProcess.CommandOptions['stdout']> = 'inherit') => {
            const compilerFlags = sdkFlags.length > 0 && basename(program) === 'clang-tidy' ? [...(args.includes('--') ? [] : ['--']), ...sdkFlags] : [];
            return runSanitized([program, ...args, ...compilerFlags, ...unparsed, ...extra], { cwd: root, stdin: 'inherit', stdout, stderr: 'inherit' });
        };
        const folders = (recorded?.folders ?? []).map((folder) => resolve(root, folder));
        const located = new Map((recorded?.sources ?? []).map((source) => [source, resolve(root, source)]));
        const compile = (round: readonly Array.NonEmptyReadonlyArray<string>[]) =>
            invocations === undefined
                ? Effect.forEach(round, (argv) => invoke(argv), { discard: true })
                : Effect.gen(function* () {
                      const staging = yield* fs.makeTempDirectoryScoped({ directory: dirname(invocations) });
                      const printed = join(staging, 'printed');
                      const teed = fs.sink(printed, { flag: 'a' }).pipe(
                          Sink.mapInputEffect((chunk: Uint8Array) => Stream.run(Stream.succeed(chunk), terminal).pipe(Effect.as(chunk))),
                          Sink.as(new Uint8Array()),
                      );
                      const outcome = yield* Effect.exit(Effect.forEach(round, (argv) => invoke(argv, [], teed), { discard: true }));
                      const current = yield* Effect.filter(yield* readInvocations(printed, invocations), ({ sources }) => Effect.map(listChanged(sources), (gone) => sources.length > 0 && gone.length === 0));
                      const merged = join(staging, 'merged');
                      yield* fs.writeFileString(merged, current.map(({ line }) => `${line}\n`).join(''));
                      yield* fs.rename(merged, invocations);
                      yield* outcome;
                  }).pipe(Effect.scoped);
        yield* Effect.forEach([...bundles.map(({ kept }) => fs.remove(kept, { recursive: true, force: true })), ...Array.fromNullishOr(invocations).map((at) => fs.makeDirectory(dirname(at), { recursive: true }))], Function.identity, { concurrency: 'unbounded', discard: true });
        yield* Effect.gen(function* () {
            yield* invocations === undefined ? Effect.void : Runtime.hold(`${invocations}.lock`);
            yield* runs.length === 0 ? Effect.void : compile(runs);
            const list =
                invocations === undefined || located.size === 0
                    ? Effect.succeed(Array.empty<string>())
                    : Effect.gen(function* () {
                          const compiled = (yield* readInvocations(invocations)).flatMap(Struct.get('sources'));
                          const written = yield* fs.stat(invocations).pipe(
                              Effect.map(({ mtime }) => Option.map(mtime, (date) => date.getTime())),
                              Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                          );
                          return [
                              ...Array.difference(located.values(), compiled),
                              ...(yield* listChanged(
                                  compiled.filter((source) => folders.some((folder) => NxWorkspace.isContained(relative(folder, source)))),
                                  Option.getOrUndefined(written),
                              )),
                          ];
                      });
            const missing = yield* list;
            const unrecorded = yield* Effect.reduce(
                recorded?.rounds ?? [],
                () => missing,
                (found, round) => (found.length === 0 ? Effect.succeed(found) : Effect.andThen(compile(round), list)),
            );
            yield* unrecorded.length === 0 ? Effect.void : NxError.of({ _tag: 'Missing', expected: 'a current Swift compiler invocation of each source', searched: unrecorded }, log ?? root);
        }).pipe(Effect.scoped);
        yield* Effect.validate(
            checks,
            (argv, index) =>
                invoke(
                    Array.map(argv, (word) => located.get(word) ?? word),
                    bundles.slice(index, index + 1).flatMap(({ written }) => ['-resultBundlePath', written]),
                ),
            { discard: true },
        ).pipe(Effect.ensuring(Effect.forEach(bundles, ({ written, kept }) => fs.remove(kept, { recursive: true, force: true }).pipe(Effect.andThen(fs.rename(written, kept)), Effect.when(fs.exists(written))), { discard: true }).pipe(Effect.orDie)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
