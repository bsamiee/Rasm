import { basename, dirname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Array, Console, Effect, FileSystem, Option, Schema } from 'effect';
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
                flags: ['-disable-concurrent-destination-testing', '-parallelize-tests-among-destinations', '-retry-tests-on-failure', '-run-tests-until-failure'],
                values: [
                    '-collect-test-diagnostics',
                    '-default-test-execution-time-allowance',
                    '-maximum-concurrent-test-device-destinations',
                    '-maximum-concurrent-test-simulator-destinations',
                    '-maximum-parallel-testing-workers',
                    '-maximum-test-execution-time-allowance',
                    '-only-test-configuration',
                    '-parallel-testing-enabled',
                    '-parallel-testing-worker-count',
                    '-skip-test-configuration',
                    '-test-iterations',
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations as argument lists' }),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Result bundle path of each invocation by index, replaced by each run' }),
        sdk: Schema.NonEmptyString.pipe(Schema.optionalKey).annotate({ description: 'Apple SDK name used to resolve the compiler sysroot and resource directory via xcrun for clang-tidy invocations' }),
        outputs: executor.outputs,
        dryRun: executor.dryRun,
    }).annotate({ description: 'Runs invocations in order without NX_ variables and with git status.branch off, stopping at the first failure' }),
    function* ({ runs, results = [], sdk, dryRun, __unparsed__: unparsed }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const stage = yield* fs.makeTempDirectoryScoped();
        const bundles = results.map((at, index) => ({ written: join(stage, `${index}.xcresult`), kept: resolve(root, at) }));
        const sdkFlags =
            sdk !== undefined && runs.some(([program]) => basename(program) === 'clang-tidy')
                ? yield* Effect.all([Effect.map(runSanitized(['xcrun', '--sdk', sdk, '--show-sdk-path'], { cwd: root }), ({ stdout }) => ['-isysroot', stdout.trim()]), Effect.map(runSanitized(['xcrun', '--sdk', sdk, 'clang', '-print-resource-dir'], { cwd: root }), ({ stdout }) => ['-resource-dir', stdout.trim()])], {
                      concurrency: 'unbounded',
                  }).pipe(Effect.map((flags) => flags.flat()))
                : [];
        const execute = Effect.forEach(
            runs,
            ([program, ...args], index) => {
                const bundle = bundles[index];
                const isClangTidy = basename(program) === 'clang-tidy';
                const resultFlags = bundle === undefined ? [] : ['-resultBundlePath', dryRun ? bundle.kept : bundle.written];
                const compilerFlags = sdkFlags.length > 0 && isClangTidy ? [...(args.includes('--') ? [] : ['--']), ...sdkFlags] : [];
                const archive = join(stage, `${index}.xctestproducts`);
                const testing = basename(program) === 'xcodebuild' && args[0] === 'test';
                const words = testing ? [...args.slice(1), ...unparsed] : [];
                const options = Array.unfold(0, (at) =>
                    Option.fromUndefinedOr(words[at]).pipe(
                        Option.map((word) => {
                            const inline = inlineTestSelector.exec(word)?.[0];
                            const name = inline ?? word;
                            const option = testOptions.get(name);
                            const takesValue = option?.takesValue === true && inline === undefined;
                            const taken = words.slice(at, at + (takesValue ? 2 : 1));
                            const phase = takesValue && (taken[1] === undefined || taken[1].startsWith('-')) ? 'native' : (option?.phase ?? (buildSetting.test(word) ? 'build' : 'native'));
                            return [{ name, phase, args: taken }, at + taken.length] as const;
                        }),
                    ),
                );
                const plan = options.findLastIndex(({ name, phase }) => name === '-testPlan' && phase === 'build');
                const selected = options.filter(({ name, phase }, at) => name !== '-testPlan' || phase !== 'build' || at === plan);
                const archived = testing && !selected.some(({ phase }) => phase === 'native') && selected.some(({ name }) => name === '-workspace');
                const steps = archived
                    ? [
                          ['build-for-testing', ...selected.flatMap((option) => (option.phase === 'test' ? [] : option.args)), '-testProductsPath', archive],
                          ['test-without-building', '-testProductsPath', archive, ...selected.flatMap((option) => (option.phase === 'build' ? [] : option.args))],
                      ]
                    : [testing ? ['test', ...selected.flatMap((option) => option.args)] : [...args, ...compilerFlags, ...unparsed]];
                const performed = Effect.forEach(
                    steps,
                    (step, phase) => {
                        const command = [program, ...step, ...resultFlags] as const;
                        return dryRun
                            ? Console.log(`would run: ${CommandLine.display(command)}`)
                            : Effect.andThen(phase > 0 && bundle !== undefined ? fs.remove(bundle.written, { recursive: true, force: true }) : Effect.void, runSanitized(command, { cwd: root, ...(isClangTidy && { env: { CLANGD_FLAGS: '--query-driver' } }), stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' })).pipe(
                                  Effect.asVoid,
                              );
                    },
                    { discard: true },
                );
                return dryRun || !archived ? performed : performed.pipe(Effect.ensuring(fs.remove(archive, { recursive: true, force: true }).pipe(Effect.orDie)));
            },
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
