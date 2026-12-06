import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Option, Path, Record, Result, Schema, String } from 'effect';
import { Toml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HK_PKL_PACKAGE = /package:\/\/github\.com\/jdx\/hk\/releases\/download\/v[^/]+\/hk@[^#]+#/gu;

// --- [MODELS] --------------------------------------------------------------------------

const LockedTool = Schema.Struct({ version: Schema.NonEmptyString });
const MiseLock = Schema.Struct({
    tools: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([LockedTool, Schema.Array(LockedTool)]))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const extractHkVersion = (lockText: string): Option.Option<string> =>
    Toml.parse(lockText).pipe(
        Result.getSuccess,
        Option.flatMap(Schema.decodeUnknownOption(MiseLock)),
        Option.flatMap(({ tools }) =>
            tools === undefined
                ? Option.none()
                : Option.orElse(Record.get(tools, 'hk'), () =>
                      Option.map(
                          Array.findFirst(Record.toEntries(tools), ([key]) => /[/:]hk$/u.test(key)),
                          ([, entry]) => entry,
                      ),
                  ),
        ),
        Option.flatMap((entry) => Array.head(Array.ensure(entry))),
        Option.map(({ version }) => version.replace(/^v/u, '')),
        Option.filter(String.isNonEmpty),
    );

const readOptionalString = (file: string) =>
    FileSystem.FileSystem.use((fs) =>
        fs.readFileString(file).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        ),
    );

const syncHkConfig = Effect.fnUntraced(function* (root: string, miseLock: string, hkConfig: string, dryRun: boolean) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const [lockPath, hkPath] = [path.resolve(root, miseLock), path.resolve(root, hkConfig)];
    const [lockText, hkText] = yield* Effect.all([readOptionalString(lockPath), readOptionalString(hkPath)], { concurrency: 'unbounded' });
    if (Option.isNone(lockText) || Option.isNone(hkText)) {
        return;
    }
    const version = extractHkVersion(lockText.value);
    if (Option.isNone(version)) {
        return;
    }
    const updated = hkText.value.replaceAll(HK_PKL_PACKAGE, () => `package://github.com/jdx/hk/releases/download/v${version.value}/hk@${version.value}#`);
    if (updated === hkText.value) {
        return;
    }
    if (dryRun) {
        yield* Console.log(`would update ${hkConfig}: hk ${version.value}`);
        return;
    }
    yield* fs.writeFileString(hkPath, updated);
    yield* Console.log(`updated ${hkConfig}: hk ${version.value}`);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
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
        if (miseLock !== undefined && hkConfig !== undefined) {
            yield* syncHkConfig(root, miseLock, hkConfig, dryRun);
        }
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
