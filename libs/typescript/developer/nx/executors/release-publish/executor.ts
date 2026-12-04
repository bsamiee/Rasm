import { Array, Config, Console, Effect, Option, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { executor, spawn } from '#/runtime';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Previews a project without a tag or credential too, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        publish: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Argument list packed files are appended to' }),
        preview: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: 'Arguments appended in a dry run, which prints the command alone without them' }),
        credential: Schema.String.annotate({ description: 'Environment variable holding the credential or the OIDC token request of trusted publishing, unset or empty skipping the publish' }),
        flag: Schema.optionalKey(Schema.String).annotate({ description: 'Flag passing the credential to a tool that reads no variable' }),
    }).annotate({
        hidden: true,
        description: 'Publishes packed files to a registry or store, and skips a project without a credential or a tag of it at HEAD',
    }),
    function* ({ publish, preview, credential, flag, dryRun, __unparsed__: words }, { files, root: cwd, tag }) {
        const [, packed, token] = yield* Effect.all([tag, files, Config.option(Config.String(credential))]);
        const command = Array.appendAll(publish, [...packed, ...words]);
        const added = dryRun ? Option.fromUndefinedOr(preview) : Option.map(token, (value): readonly string[] => (flag === undefined ? [] : [flag, value]));
        yield* Option.match(added, {
            onNone: () => Console.log(dryRun ? `would run: ${CommandLine.display(command)}` : `skipped ${CommandLine.display(command)}: ${credential} not set`),
            onSome: (more) => spawn(Array.appendAll(command, more), { cwd, stdout: 'inherit', stderr: 'inherit' }),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
