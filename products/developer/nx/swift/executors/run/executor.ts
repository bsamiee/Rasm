import { basename, dirname, join, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Array, Console, Effect, FileSystem, Match, Option, Schema, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [MODELS] --------------------------------------------------------------------------

const isCrossDevice = Schema.is(Schema.Struct({ code: Schema.Literal('EXDEV') }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const testOptions = new Map<string, { readonly phase: 'build' | 'test' | 'both' | 'native'; readonly takesValue: boolean }>(
    (
        [
            {
                phase: 'build',
                flags: [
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
                ],
                values: ['-arch', '-clonedSourcePackagesDirPath', '-configuration', '-derivedDataPath', '-enableAddressSanitizer', '-enableThreadSanitizer', '-enableUndefinedBehaviorSanitizer', '-jobs', '-packageCachePath', '-scheme', '-sdk', '-testPlan', '-workspace', '-xcconfig'],
            },
            {
                phase: 'test',
                flags: ['-disable-concurrent-destination-testing', '-disable-performance-metrics', '-parallelize-tests-among-destinations', '-retry-tests-on-failure', '-run-tests-until-failure'],
                values: [
                    '-collect-test-diagnostics',
                    '-default-test-execution-time-allowance',
                    '-enablePerformanceTestsDiagnostics',
                    '-maximum-concurrent-test-device-destinations',
                    '-maximum-concurrent-test-simulator-destinations',
                    '-maximum-parallel-testing-workers',
                    '-maximum-test-execution-time-allowance',
                    '-maximum-test-repetition-count',
                    '-only-test-configuration',
                    '-parallel-testing-enabled',
                    '-parallel-testing-worker-count',
                    '-skip-test-configuration',
                    '-test-iterations',
                    '-test-repetition-mode',
                    '-test-repetition-relaunch-enabled',
                    '-test-timeouts-enabled',
                    '-testLanguage',
                    '-testRegion',
                ],
            },
            {
                phase: 'both',
                flags: ['-allowProvisioningDeviceRegistration', '-allowProvisioningUpdates', '-quiet', '-verbose'],
                values: ['-destination', '-destination-timeout', '-enableCodeCoverage', '-only-testing', '-resultBundleVersion', '-skip-testing', '-toolchain'],
            },
            {
                phase: 'native',
                flags: ['-enumerate-tests', '-help', '-json', '-list', '-showBuildSettings', '-showBuildSettingsForIndex', '-showTestPlans', '-showdestinations', '-showsdks', '-usage', '-version'],
                values: ['-project', '-resultStreamPath', '-test-enumeration-format', '-test-enumeration-output-path', '-test-enumeration-style'],
            },
        ] as const
    ).flatMap(({ phase, flags, values }) => [...flags.map((flag) => [flag, { phase, takesValue: false }] as const), ...values.map((flag) => [flag, { phase, takesValue: true }] as const)]),
);

const inlineTestSelector = /^-(?:only|skip)-testing(?=:)/u;
const buildSetting = /^[A-Za-z_]\w*=/u;
const BUILD_INVARIANT_BOTH = new Set(['-only-testing', '-skip-testing', '-quiet', '-verbose', '-destination-timeout', '-resultBundleVersion']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations as argument lists' }),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each invocation by index, replaced by each run' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        testStamp: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Workspace-relative stamp path pairing cached build-for-testing outputs with local DerivedData' }),
        outputs: executor.outputs,
        dryRun: executor.dryRun,
    }).annotate({ description: 'Runs invocations in order without NX_ variables and with git status.branch off, stopping at the first failure' }),
    function* ({ runs, results = [], sdk, testStamp, dryRun, __unparsed__: unparsed }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const stage = yield* fs.makeTempDirectoryScoped();
        const bundles = results.map((at, index) => ({ written: join(stage, `${index}.xcresult`), kept: resolve(root, at) }));
        const sdkFlags =
            sdk !== undefined && runs.some(([program]) => basename(program) === 'clang-tidy')
                ? yield* Effect.all([Effect.map(runSanitized(['xcrun', '--sdk', sdk, '--show-sdk-path'], { cwd: root }), ({ stdout }) => ['-isysroot', stdout.trim()]), Effect.map(runSanitized(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'], { cwd: root }), ({ stdout }) => ['-resource-dir', stdout.trim()])], {
                      concurrency: 'unbounded',
                  }).pipe(Effect.map((flags) => flags.flat()))
                : [];
        const buildToken = testStamp === undefined || dryRun ? undefined : SecureRandom.uuidV7Unsafe();
        const execute = Effect.forEach(
            runs,
            Effect.fnUntraced(function* ([program, ...args], index) {
                const bundle = bundles[index];
                const isClangTidy = basename(program) === 'clang-tidy';
                const resultFlags = bundle === undefined ? [] : ['-resultBundlePath', dryRun ? bundle.kept : bundle.written];
                const compilerFlags = sdkFlags.length > 0 && isClangTidy ? [...(args.includes('--') ? [] : ['--']), ...sdkFlags] : [];
                const [action] = args;
                const isXcode = basename(program) === 'xcodebuild';
                const testing = isXcode && (action === 'test' || action === 'test-without-building');
                const buildingForTesting = isXcode && action === 'build-for-testing';
                const flagValue = (argv: readonly string[], flag: string) => {
                    const pos = argv.lastIndexOf(flag);
                    return pos === -1 ? undefined : argv[pos + 1];
                };
                const configuredCount = Math.max(0, args.length - 1);
                const words = testing ? [...args.slice(1), ...unparsed] : [];
                const options = Array.unfold(0, (at) =>
                    Option.fromUndefinedOr(words[at]).pipe(
                        Option.map((word) => {
                            const inline = inlineTestSelector.exec(word)?.[0];
                            const name = inline ?? word;
                            const option = testOptions.get(name);
                            const next = words[at + 1];
                            const unknownFlag = option === undefined && inline === undefined && word.startsWith('-') && !buildSetting.test(word);
                            const unknownValue = unknownFlag && next !== undefined && !next.startsWith('-') && !buildSetting.test(next);
                            const takesValue = (option?.takesValue === true && inline === undefined) || unknownValue;
                            const taken = words.slice(at, at + (takesValue ? 2 : 1));
                            const phase = UndefinedOr.match(option, {
                                onDefined: (known) => (known.takesValue && inline === undefined && (taken[1] === undefined || taken[1].startsWith('-')) ? 'native' : known.phase),
                                onUndefined: () =>
                                    Match.value({ setting: buildSetting.test(word), flag: unknownFlag }).pipe(
                                        Match.when({ setting: true }, () => 'build' as const),
                                        Match.when({ flag: true }, () => 'test' as const),
                                        Match.orElse(() => 'native' as const),
                                    ),
                            });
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
                const readStamp = (file: string) =>
                    fs.readFileString(file).pipe(
                        Effect.map((text) => text.trim()),
                        Effect.option,
                    );
                const writeStamp = (file: string, token: string) => fs.makeDirectory(dirname(file), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(file, `${token}\n`)));
                const invoke = (step: readonly string[]) => {
                    const command = [program, ...step, ...resultFlags] as const;
                    return dryRun ? Console.log(`would run: ${CommandLine.display(command)}`) : runSanitized(command, { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }).pipe(Effect.asVoid);
                };
                yield* workspaceTest
                    ? Effect.gen(function* () {
                          const prefix = [scheme, ...Array.fromNullishOr(selected.find(({ name }) => name === '-testPlan')?.args[1])].join('_');
                          const product = Effect.gen(function* () {
                              const entries = (yield* fs.exists(productsDir)) ? yield* fs.readDirectory(productsDir) : [];
                              const matches = entries.filter((entry) => entry.endsWith('.xctestrun') && entry.slice(0, entry.lastIndexOf('_')) === prefix);
                              const files = yield* Effect.forEach(matches, (entry) => fs.stat(join(productsDir, entry)).pipe(Effect.map(({ mtime }) => ({ entry, time: Option.match(mtime, { onNone: () => 0, onSome: (date) => date.getTime() }) }))));
                              return files.toSorted((a, b) => b.time - a.time).at(0)?.entry;
                          });
                          const reuse = action === 'test-without-building' && !unparsedOverridesBuild;
                          const expected = cachedStamp === undefined ? Option.none<string>() : yield* readStamp(cachedStamp);
                          const current = localStamp === undefined ? Option.none<string>() : yield* readStamp(localStamp);
                          const matches = cachedStamp === undefined || (Option.isSome(expected) && expected.value.length > 0 && Option.contains(current, expected.value));
                          const existing = reuse && matches ? yield* product : undefined;
                          const rebuild = !reuse || (!dryRun && existing === undefined);
                          yield* rebuild ? invoke(['build-for-testing', ...selected.flatMap((option) => (option.phase === 'test' ? [] : option.args))]) : Effect.void;
                          const pattern = `${prefix}_*.xctestrun`;
                          const entry = existing ?? (dryRun ? pattern : yield* product);
                          const file = yield* entry === undefined ? Effect.fail(NxError.of({ _tag: 'Missing', expected: pattern, searched: [productsDir] }, scheme)) : Effect.succeed(join(productsDir, entry));
                          yield* rebuild && !dryRun && localStamp !== undefined && buildToken !== undefined ? writeStamp(localStamp, reuse && Option.isSome(expected) ? expected.value : buildToken) : Effect.void;
                          yield* rebuild && !dryRun && bundle !== undefined ? fs.remove(bundle.written, { recursive: true, force: true }) : Effect.void;
                          yield* invoke(['test-without-building', '-xctestrun', file, ...selected.flatMap((option) => (option.phase === 'build' ? [] : option.args))]);
                      })
                    : invoke(testing ? [action === 'test-without-building' ? 'test' : action, ...selected.flatMap((option) => option.args)] : [...args, ...compilerFlags, ...unparsed]);
                yield* buildingForTesting && cachedStamp !== undefined && localStamp !== undefined && buildToken !== undefined ? Effect.all([writeStamp(cachedStamp, buildToken), writeStamp(localStamp, buildToken)], { concurrency: 'unbounded', discard: true }) : Effect.void;
            }),
            { discard: true },
        );
        yield* dryRun
            ? execute
            : Effect.forEach(bundles, ({ kept }) => fs.remove(kept, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true }).pipe(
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
