import { Array, Config, Console, Effect, Option, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { executor, spawn } from '#/runtime';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints what the run publishes and publishes nothing, as NX_DRY_RUN=true does' }).pipe(Schema.optionalKey),
        publish: Schema.NonEmptyArray(Schema.String).annotate({ description: "The tool's publish argument list, followed by each file the target's dependentTasksOutputFiles inputs match" }),
        preview: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: "Arguments the tool's own dry run adds to publish, run under a dry run in place of publish; absent prints publish and runs nothing" }),
        credential: Schema.String.annotate({ description: "Environment variable holding the destination's credential, an OIDC token request for a registry's trusted publishing included, where it is unset or empty the run publishes nothing, names it, and succeeds" }),
        flag: Schema.optionalKey(Schema.String).annotate({ description: 'Argument the tool takes the credential under, for a tool reading no variable itself' }),
    }).annotate({
        title: 'Publish',
        hidden: true,
        description:
            "Delivers the files a project's packaging targets wrote to its registry or store through its tool's own publish command where the destination's credential is set and the checked-out commit holds the project's tag nx release made from release.releaseTag.pattern, and names the missing variable or tag where it is not; runs through nx release publish, a dry run previewing every project",
    }),
    function* ({ publish, preview, credential, flag, dryRun, __unparsed__: words }, { files, root: cwd, tag }) {
        const [, packed, token] = yield* Effect.all([tag, files, Config.option(Config.String(credential))]);
        const command = Array.appendAll(publish, [...packed, ...words]);
        const added = dryRun ? Option.fromUndefinedOr(preview) : Option.map(token, (value): readonly string[] => (flag === undefined ? [] : [flag, value]));
        yield* Option.match(added, {
            onNone: () => Console.log(dryRun ? `Would run ${CommandLine.display(command)}` : `Skipped ${CommandLine.display(command)}: ${credential} is not set`),
            onSome: (more) => spawn(Array.appendAll(command, more), { cwd, stdout: 'inherit', stderr: 'inherit' }),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
