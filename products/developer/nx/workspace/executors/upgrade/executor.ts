import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Effect, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradeWorkspace = executor(
    Schema.Struct({
        environments: Schema.Array(Schema.NonEmptyString)
            .annotate({ description: 'Locked mise environment names bumped independently after the default lockfile', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        dryRun: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Previews upgrades and lockfile bumps without writing files, default from NX_DRY_RUN' }),
    }).annotate({
        description: 'Upgrades mise tools and bumps each locked mise environment independently',
    }),
    function* ({ environments, dryRun, __unparsed__ }, { root }) {
        yield* Effect.forEach([['upgrade'], ['lock', '--bump'], ...environments.map((environment) => ['--env', environment, 'lock', '--bump'])], (args) => run(['mise', ...args, ...(dryRun ? ['--dry-run'] : []), ...__unparsed__], { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeWorkspace };
