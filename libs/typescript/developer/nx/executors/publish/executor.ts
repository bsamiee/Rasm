import { Array, Config, Effect, Option, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { deliver } from '#/deliver';
import { Dry, spawned, Words } from '#/runtime';

// --- [MODELS] --------------------------------------------------------------------------

const Publish = Dry.mapFields(
    Struct.assign({
        publish: Schema.NonEmptyArray(Schema.String).annotate({ description: "The tool's publish argument list, followed by each file the target's dependentTasksOutputFiles inputs match" }),
        preview: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: "Arguments the tool's own dry run adds to publish, run under a dry run in place of publish; absent prints publish and runs nothing" }),
        credential: Schema.String.annotate({ description: "Environment variable holding the destination's credential, an OIDC token request for a registry's trusted publishing included, where it is unset or empty the run publishes nothing, names it, and succeeds" }),
        flag: Schema.optionalKey(Schema.String).annotate({ description: 'Argument the tool takes the credential under, for a tool reading no variable itself' }),
        __unparsed__: Words,
    }),
).annotate({
    title: 'Publish',
    hidden: true,
    description:
        "Delivers the files a project's packaging targets wrote to its registry or store through its tool's own publish command where the destination's credential is set and the checked-out commit holds the project's tag nx release made from release.releaseTag.pattern, and names the missing variable or tag where it is not; runs through nx release publish, a dry run previewing every project",
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = deliver(Publish, function* ({ publish, preview, credential, flag, dryRun, __unparsed__: words }, { files, root: cwd }) {
    const [packed, token] = yield* Effect.all([files, Config.option(Config.String(credential))]);
    const command = Array.appendAll(publish, [...packed, ...words]);
    const added = dryRun ? Option.fromUndefinedOr(preview) : Option.map(token, (value): readonly string[] => (flag === undefined ? [] : [flag, value]));
    yield* Option.match(added, {
        onNone: () => Effect.annotateLogs(Effect.logWithLevel(dryRun ? 'Info' : 'Warn')('skipped'), { command: CommandLine.display(command), dryRun, unset: !dryRun && credential }),
        onSome: (more) => spawned(Array.appendAll(command, more), { cwd, stdout: 'inherit', stderr: 'inherit' }),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Publish };
