import { basename, dirname, join, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Array, Console, Effect, FileSystem, Option, Schema, Sink, Stdio, Stream, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INLINE_TEST_SELECTOR = /^-(?:only|skip)-testing(?=:)/v;
const ASSIGNMENT = /^-?[A-Z_a-z]\w*=/v;
const BUILD_INVARIANT_BOTH = new Set(['-only-testing', '-skip-testing', '-quiet', '-verbose', '-destination-timeout', '-resultBundleVersion']);
const XCODE_OPTIONS = new Map<string, readonly ['build' | 'both' | 'native', boolean]>([
    ...[
        '-disableAutomaticPackageResolution',
        '-disablePackageRepositoryCache',
        '-hideShellScriptEnvironment',
        '-onlyUsePackageVersionsFromResolvedFile',
        '-parallelizeTargets',
        '-showBuildTimingSummary',
        '-skipMacroValidation',
        '-skipPackagePluginValidation',
        '-skipPackageSignatureValidation',
        '-skipPackageUpdates',
    ].map((f) => [f, ['build', false] as const] as const),
    ...['-arch', '-clonedSourcePackagesDirPath', '-configuration', '-derivedDataPath', '-enableAddressSanitizer', '-enableThreadSanitizer', '-enableUndefinedBehaviorSanitizer', '-jobs', '-packageCachePath', '-scheme', '-sdk', '-testPlan', '-workspace', '-xcconfig'].map((f) => [f, ['build', true] as const] as const),
    ...['-allowProvisioningDeviceRegistration', '-allowProvisioningUpdates', '-quiet', '-verbose'].map((f) => [f, ['both', false] as const] as const),
    ...['-destination', '-destination-timeout', '-enableCodeCoverage', '-only-testing', '-resultBundleVersion', '-skip-testing', '-toolchain'].map((f) => [f, ['both', true] as const] as const),
    ...['-enumerate-tests', '-help', '-json', '-list', '-showBuildSettings', '-showBuildSettingsForIndex', '-showTestPlans', '-showdestinations', '-showsdks', '-usage', '-version'].map((f) => [f, ['native', false] as const] as const),
    ...['-project', '-resultStreamPath', '-test-enumeration-format', '-test-enumeration-output-path', '-test-enumeration-style'].map((f) => [f, ['native', true] as const] as const),
]);

// --- [MODELS] --------------------------------------------------------------------------

const isCrossDevice = Schema.is(Schema.Struct({ code: Schema.Literal('EXDEV') }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const flagValue = (argv: readonly string[], flag: string) => (argv.lastIndexOf(flag) === -1 ? undefined : argv[argv.lastIndexOf(flag) + 1]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations as argument lists, run in order up to the first failure' }),
        checks: executor.defaulted(Schema.String.pipe(Schema.NonEmptyArray, Schema.Array), [], 'Invocations as argument lists run in order once every run succeeds, each past a failure, failing with each failure once all finish'),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each invocation by index over runs then checks, replaced by each run' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        testStamp: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Workspace-relative stamp path pairing cached build-for-testing outputs with local DerivedData' }),
        log: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Workspace-relative file receiving the standard output of every xcodebuild invocation beside the terminal, emptied before the first run' }),
        outputs: executor.outputs,
        dryRun: executor.dryRun,
    }).annotate({ description: 'Runs invocations in order without NX_ variables and with git status.branch off, stopping at the first failed run, then every check, failing with each failed check' }),
    function* ({ runs, checks, results = [], sdk, testStamp, log, dryRun, __unparsed__: unparsed }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const terminal = (yield* Stdio.Stdio).stdout({ endOnDone: false });
        const stage = yield* fs.makeTempDirectoryScoped();
        const logged = Array.fromNullishOr(log).map((at) => resolve(root, at));
        const bundles = results.map((at, index) => ({ written: join(stage, `${index}.xcresult`), kept: resolve(root, at) }));
        const sdkFlags =
            sdk !== undefined && [...runs, ...checks].some(([program]) => basename(program) === 'clang-tidy')
                ? (yield* Effect.all([Effect.map(runSanitized(['xcrun', '--sdk', sdk, '--show-sdk-path'], { cwd: root }), ({ stdout }) => ['-isysroot', stdout.trim()]), Effect.map(runSanitized(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'], { cwd: root }), ({ stdout }) => ['-resource-dir', stdout.trim()])], {
                      concurrency: 'unbounded',
                  })).flat()
                : [];
        const buildToken = testStamp === undefined || dryRun ? undefined : SecureRandom.uuidV7Unsafe();
        const readStamp = (file: string) =>
            fs.readFileString(file).pipe(
                Effect.map((text) => text.trim()),
                Effect.option,
            );
        const writeStamp = (file: string, token: string) => fs.makeDirectory(dirname(file), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(file, `${token}\n`)));
        const invocation = Effect.fnUntraced(function* ([program, ...args]: Array.NonEmptyReadonlyArray<string>, index: number) {
            const bundle = bundles[index];
            const resultFlags = bundle === undefined ? [] : ['-resultBundlePath', dryRun ? bundle.kept : bundle.written];
            const compilerFlags = sdkFlags.length > 0 && basename(program) === 'clang-tidy' ? [...(args.includes('--') ? [] : ['--']), ...sdkFlags] : [];
            const [action] = args;
            const isXcode = basename(program) === 'xcodebuild';
            const testing = isXcode && (action === 'test' || action === 'test-without-building');
            const testWords = testing ? [...args.slice(1), ...unparsed] : [];
            const configuredCount = Math.max(0, args.length - 1);
            const options = Array.unfold(0, (at) =>
                Option.fromUndefinedOr(testWords[at]).pipe(
                    Option.map((word) => {
                        const inline = INLINE_TEST_SELECTOR.exec(word)?.[0];
                        const name = inline ?? word;
                        const known = XCODE_OPTIONS.get(name);
                        const next = testWords[at + 1];
                        const unknownFlag = known === undefined && inline === undefined && word.startsWith('-') && !ASSIGNMENT.test(word);
                        const takesValue = (known?.[1] === true && inline === undefined) || (unknownFlag && next !== undefined && !next.startsWith('-') && !ASSIGNMENT.test(next));
                        const taken = testWords.slice(at, at + (takesValue ? 2 : 1));
                        const fallback = ASSIGNMENT.test(word) ? 'build' : 'native';
                        const phase: 'build' | 'test' | 'both' | 'native' = UndefinedOr.match(known, { onDefined: ([group, needsValue]) => (needsValue && inline === undefined && (taken[1] === undefined || taken[1].startsWith('-')) ? 'native' : group), onUndefined: () => (unknownFlag ? 'test' : fallback) });
                        return [{ name, phase, args: taken, fromUnparsed: at >= configuredCount }, at + taken.length] as const;
                    }),
                ),
            );
            const plan = options.findLastIndex(({ name, phase }) => name === '-testPlan' && phase !== 'native');
            const selected = options.filter(({ name, phase }, at) => name !== '-testPlan' || phase === 'native' || at === plan);
            const unparsedOverridesBuild = selected.some(({ fromUnparsed, phase, name }) => fromUnparsed && (phase === 'build' || (phase === 'both' && !BUILD_INVARIANT_BOTH.has(name))));
            const derivedData = testing ? selected.findLast(({ name }) => name === '-derivedDataPath')?.args[1] : flagValue(args, '-derivedDataPath');
            const scheme = testing ? selected.findLast(({ name }) => name === '-scheme')?.args[1] : flagValue(args, '-scheme');
            const productsDir = derivedData === undefined ? undefined : join(resolve(root, derivedData), 'Build', 'Products');
            const workspaceTest = testing && productsDir !== undefined && scheme !== undefined && selected.some(({ name }) => name === '-workspace') && !selected.some(({ phase }) => phase === 'native');
            const localStamp = productsDir !== undefined && scheme !== undefined ? join(productsDir, `.nx-${scheme}.stamp`) : undefined;
            const cachedStamp = testStamp === undefined ? undefined : resolve(root, testStamp);
            const output = Array.match(isXcode ? logged : [], {
                onEmpty: () => 'inherit' as const,
                onNonEmpty: ([at]) =>
                    fs.sink(at, { flag: 'a' }).pipe(
                        Sink.mapInputEffect((chunk: Uint8Array) => Stream.run(Stream.succeed(chunk), terminal).pipe(Effect.as(chunk))),
                        Sink.as(new Uint8Array()),
                    ),
            });
            const invoke = (step: readonly string[]) => (dryRun ? Console.log(`would run: ${CommandLine.display([program, ...step, ...resultFlags])}`) : runSanitized([program, ...step, ...resultFlags], { cwd: root, stdin: 'inherit', stdout: output, stderr: 'inherit' }).pipe(Effect.asVoid));
            yield* workspaceTest
                ? Effect.gen(function* () {
                      const prefix = [scheme, ...Array.fromNullishOr(selected.find(({ name }) => name === '-testPlan')?.args[1])].join('_');
                      const findXctestrun = Effect.gen(function* () {
                          const entries = (yield* fs.exists(productsDir)) ? (yield* fs.readDirectory(productsDir)).filter((entry) => entry.endsWith('.xctestrun') && entry.slice(0, entry.lastIndexOf('_')) === prefix) : [];
                          const timed = yield* Effect.forEach(entries, (entry) => fs.stat(join(productsDir, entry)).pipe(Effect.map(({ mtime }) => ({ entry, time: Option.match(mtime, { onNone: () => 0, onSome: (d) => d.getTime() }) }))));
                          return timed.toSorted((a, b) => b.time - a.time).at(0)?.entry;
                      });
                      const reuse = action === 'test-without-building' && !unparsedOverridesBuild;
                      const [expected, current] = yield* Effect.all([cachedStamp === undefined ? Effect.succeedNone : readStamp(cachedStamp), localStamp === undefined ? Effect.succeedNone : readStamp(localStamp)]);
                      const matches = cachedStamp === undefined || (Option.isSome(expected) && expected.value.length > 0 && Option.contains(current, expected.value));
                      const existing = reuse && matches ? yield* findXctestrun : undefined;
                      const rebuild = !reuse || (!dryRun && existing === undefined);
                      yield* rebuild ? invoke(['build-for-testing', ...selected.flatMap((o) => (o.phase === 'test' ? [] : o.args))]) : Effect.void;
                      const entry = existing ?? (dryRun ? `${prefix}_*.xctestrun` : yield* findXctestrun);
                      const file = yield* entry === undefined ? Effect.fail(NxError.of({ _tag: 'Missing', expected: `${prefix}_*.xctestrun`, searched: [productsDir] }, scheme)) : Effect.succeed(join(productsDir, entry));
                      yield* rebuild && !dryRun && localStamp !== undefined && buildToken !== undefined ? writeStamp(localStamp, reuse && Option.isSome(expected) ? expected.value : buildToken) : Effect.void;
                      yield* rebuild && !dryRun && bundle !== undefined ? fs.remove(bundle.written, { recursive: true, force: true }) : Effect.void;
                      yield* invoke(['test-without-building', '-xctestrun', file, ...selected.flatMap((o) => (o.phase === 'build' ? [] : o.args))]);
                  })
                : invoke(testing ? [action === 'test-without-building' ? 'test' : action, ...selected.flatMap((o) => o.args)] : [...args, ...compilerFlags, ...unparsed]);
            yield* isXcode && action === 'build-for-testing' && cachedStamp !== undefined && localStamp !== undefined && buildToken !== undefined ? Effect.all([writeStamp(cachedStamp, buildToken), writeStamp(localStamp, buildToken)], { concurrency: 'unbounded', discard: true }) : Effect.void;
        });
        const execute = Effect.forEach(runs, invocation, { discard: true }).pipe(Effect.andThen(Effect.validate(checks, (argv, at) => invocation(argv, runs.length + at), { discard: true })));
        yield* dryRun
            ? execute
            : Effect.all([Effect.forEach(bundles, ({ kept }) => fs.remove(kept, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true }), Effect.forEach(logged, (at) => fs.makeDirectory(dirname(at), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(at, ''))), { discard: true })], {
                  concurrency: 'unbounded',
                  discard: true,
              }).pipe(
                  Effect.andThen(execute),
                  Effect.ensuring(
                      Effect.forEach(
                          bundles,
                          ({ written, kept }) =>
                              fs.makeDirectory(dirname(kept), { recursive: true }).pipe(
                                  Effect.andThen(fs.rename(written, kept)),
                                  Effect.catchIf(
                                      ({ reason }) => reason._tag === 'Unknown' && isCrossDevice(reason.cause),
                                      () => fs.copy(written, kept).pipe(Effect.andThen(fs.remove(written, { recursive: true, force: true }))),
                                  ),
                                  Effect.when(fs.exists(written)),
                              ),
                          { discard: true },
                      ).pipe(Effect.orDie),
                  ),
              );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { run };
