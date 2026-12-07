import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Option, Path, Record, Result, Schema, String } from 'effect';
import { Toml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HK_PKL_PACKAGE = /package:\/\/github\.com\/jdx\/hk\/releases\/download\/v[^/]+\/hk@[^#]+#/gu;

// --- [MODELS] --------------------------------------------------------------------------

const LockedTool = Schema.Struct({ version: Schema.NonEmptyString });
const MiseLock = Schema.Struct({ tools: Schema.Record(Schema.String, Schema.Union([LockedTool, Schema.Array(LockedTool)])) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradeWorkspace = executor(
    Schema.Struct({
        environments: Schema.Array(Schema.String)
            .annotate({ description: 'Locked mise environment names bumped independently after the default lockfile', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        miseLock: Schema.optionalKey(Schema.String).annotate({ description: 'Default mise.lock path relative to the workspace root for reading the locked hk version' }),
        hkConfig: Schema.optionalKey(Schema.String).annotate({ description: 'Path to hk.pkl relative to the workspace root whose hk@<version> URIs stay synced with mise.lock' }),
        dryRun: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Previews upgrades, lockfile bumps, and hk.pkl version updates without writing files, default from NX_DRY_RUN' }),
    }).annotate({
        description: 'Upgrades mise tools, bumps each locked mise environment independently, and keeps hk.pkl synchronized with the locked hk version',
    }),
    function* ({ environments, miseLock, hkConfig, dryRun, __unparsed__ }, { root }) {
        const flag = dryRun ? ['--dry-run'] : [];
        yield* run(['mise', 'upgrade', ...flag, ...__unparsed__], { cwd: root, stdout: 'inherit', stderr: 'inherit' });
        yield* Effect.forEach([[], ...Array.dedupe(environments.filter(String.isNonEmpty)).map((environment) => ['--env', environment])], (envFlag) => run(['mise', ...envFlag, 'lock', '--bump', ...flag, ...__unparsed__], { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* Effect.gen(function* () {
            const [lock, config] = yield* Effect.all([Effect.fromNullishOr(miseLock), Effect.fromNullishOr(hkConfig)]);
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const hkPath = path.resolve(root, config);
            const readOptional = (file: string) =>
                fs.readFileString(file).pipe(
                    Effect.asSome,
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                );
            const [lockText, current] = yield* Effect.all([readOptional(path.resolve(root, lock)), readOptional(hkPath)], { concurrency: 'unbounded' }).pipe(Effect.flatMap((reads) => Effect.fromOption(Option.all(reads))));
            const version = yield* Toml.parse(lockText).pipe(
                Result.getSuccess,
                Option.flatMap(Schema.decodeUnknownOption(MiseLock)),
                Option.flatMap(({ tools }) =>
                    Option.orElse(Record.get(tools, 'hk'), () =>
                        Option.map(
                            Record.findFirst(tools, (_, key) => /[/:]hk$/u.test(key)),
                            ([, entry]) => entry,
                        ),
                    ),
                ),
                Option.flatMap((entry) => Array.head(Array.ensure(entry))),
                Option.map((tool) => tool.version.replace(/^v/u, '')),
                Option.filter(String.isNonEmpty),
                Effect.fromOption,
            );
            const updated = current.replaceAll(HK_PKL_PACKAGE, () => `package://github.com/jdx/hk/releases/download/v${version}/hk@${version}#`);
            yield* Effect.when(dryRun ? Console.log(`would update ${config}: hk ${version}`) : fs.writeFileString(hkPath, updated).pipe(Effect.andThen(Console.log(`updated ${config}: hk ${version}`))), Effect.succeed(updated !== current));
        }).pipe(Effect.catchNoSuchElement);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeWorkspace };
