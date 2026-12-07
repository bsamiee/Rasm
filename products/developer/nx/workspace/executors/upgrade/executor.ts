import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Option, Path, Record, Result, Schema, String } from 'effect';
import { Toml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HK_PKL_PACKAGE = /package:\/\/github\.com\/jdx\/hk\/releases\/download\/v[^/]+\/hk@[^#]+#/gu;

// --- [MODELS] --------------------------------------------------------------------------

const LockedTool = Schema.Struct({ version: Schema.NonEmptyString });
const MiseLock = Schema.Struct({ tools: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([LockedTool, Schema.Array(LockedTool)]))) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const extractHkVersion = (lockText: string): Option.Option<string> =>
    Toml.parse(lockText).pipe(
        Result.getSuccess,
        Option.flatMap(Schema.decodeUnknownOption(MiseLock)),
        Option.flatMap(({ tools }) => Option.fromUndefinedOr(tools)),
        Option.flatMap((tools) => Option.orElse(Record.get(tools, 'hk'), () => Array.findFirst(Record.toEntries(tools), ([key]) => /[/:]hk$/u.test(key)).pipe(Option.map(([, entry]) => entry)))),
        Option.flatMap((entry) => Array.head(Array.ensure(entry))),
        Option.map(({ version }) => version.replace(/^v/u, '')),
        Option.filter(String.isNonEmpty),
    );

const syncHkConfig = Effect.fnUntraced(function* (root: string, miseLock: string, hkConfig: string, dryRun: boolean) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const readOptional = (file: string) =>
        fs.readFileString(file).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
    const [lockPath, hkPath] = [path.resolve(root, miseLock), path.resolve(root, hkConfig)];
    const [lockText, hkText] = yield* Effect.all([readOptional(lockPath), readOptional(hkPath)], { concurrency: 'unbounded' });
    const planned = Option.all([Option.flatMap(lockText, extractHkVersion), hkText]).pipe(
        Option.map(([version, current]) => ({ version, current, updated: current.replaceAll(HK_PKL_PACKAGE, () => `package://github.com/jdx/hk/releases/download/v${version}/hk@${version}#`) })),
        Option.filter(({ current, updated }) => updated !== current),
    );
    yield* Option.match(planned, {
        onNone: () => Effect.void,
        onSome: ({ version, updated }) => (dryRun ? Console.log(`would update ${hkConfig}: hk ${version}`) : fs.writeFileString(hkPath, updated).pipe(Effect.andThen(Console.log(`updated ${hkConfig}: hk ${version}`)))),
    });
});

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
    function* ({ environments, miseLock, hkConfig, dryRun, __unparsed__: words }, { root }) {
        const flag = dryRun ? (['--dry-run'] as const) : ([] as const);
        const uniqueEnvs = Array.dedupe(environments.filter(String.isNonEmpty));
        yield* run(['mise', 'upgrade', ...flag, ...words], { cwd: root, stdout: 'inherit', stderr: 'inherit' });
        yield* Effect.forEach([[], ...uniqueEnvs.map((environment) => ['--env', environment] as const)], (envFlag) => run(['mise', ...envFlag, 'lock', '--bump', ...flag, ...words], { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* Option.match(Option.all([Option.fromUndefinedOr(miseLock), Option.fromUndefinedOr(hkConfig)]), {
            onNone: () => Effect.void,
            onSome: ([lock, config]) => syncHkConfig(root, lock, config, dryRun),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeWorkspace };
