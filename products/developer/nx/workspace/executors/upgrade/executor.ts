import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Console, Effect, FileSystem, Option, Path, Schema, SemVer, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HK_PACKAGE = /package:\/\/github\.com\/jdx\/hk\/releases\/download\/v[^/]+\/hk@[^#]+#/gu;

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        environments: Schema.Array(Schema.NonEmptyString)
            .annotate({ description: 'Locked mise environment names bumped independently after the default lockfile', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        hkConfig: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'hk.pkl path relative to the workspace root whose package:// hk imports move to the hk version mise resolves' }),
        dryRun: executor.dryRun,
    }).annotate({
        description: 'Upgrades mise tools, bumps each locked mise environment independently, and moves hk.pkl package imports to the hk version mise resolves',
    }),
    function* ({ environments, hkConfig, dryRun, __unparsed__ }, { root }) {
        yield* Effect.forEach([['upgrade'], ['lock', '--bump'], ...environments.map((environment) => ['--env', environment, 'lock', '--bump'])], (args) => run(['mise', ...args, ...(dryRun ? ['--dry-run'] : []), ...__unparsed__], { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* Effect.forEach(
            Option.fromUndefinedOr(hkConfig).pipe(Option.toArray),
            Effect.fnUntraced(function* (config) {
                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const file = path.resolve(root, config);
                const [{ stdout }, current] = yield* Effect.all([run(['mise', 'current', 'hk'], { cwd: root }), fs.readFileString(file)], { concurrency: 'unbounded' });
                const version = SemVer.format(yield* Schema.decodeEffect(Schema.SemVerFromString)(String.trim(stdout)));
                const updated = current.replaceAll(HK_PACKAGE, `package://github.com/jdx/hk/releases/download/v${version}/hk@${version}#`);
                if (updated !== current) {
                    yield* dryRun ? Console.log(`would move ${config} to hk ${version}`) : fs.writeFileString(file, updated).pipe(Effect.andThen(Console.log(`moved ${config} to hk ${version}`)));
                }
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
