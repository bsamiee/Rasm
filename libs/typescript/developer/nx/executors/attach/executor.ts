import { Console, Effect, Option, Record, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { executor, spawn } from '#/runtime';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({ dryRun: Schema.Boolean.annotate({ description: 'Previews a project without a tag too, default from NX_DRY_RUN' }).pipe(Schema.optionalKey) }).annotate({
        description: 'Uploads packed files to the GitHub release of a tag of the project at HEAD, replacing files of the same name and creating a missing release, and skips a project without that tag',
    }),
    function* ({ dryRun, __unparsed__: words }, { files, root: cwd, tag }) {
        const [released, packed] = yield* Effect.all([tag, files]);
        const name = Option.match(released, { onNone: () => '<tag>', onSome: Struct.get('tag') });
        const commands = Record.map({ upload: '--clobber', create: '--verify-tag' }, (flag, verb) => ['gh', 'release', verb, name, flag, ...packed, ...words] as const);
        const release = spawn(['gh', 'api', 'graphql', '-F', `query={ repository(owner: "{owner}", name: "{repo}") { release(tagName: ${JSON.stringify(name)}) { tagName } } }`, '--jq', '.data.repository.release.tagName'], { cwd });
        yield* dryRun ? Console.log(`would run: ${CommandLine.display(commands.upload)}\nwould run with no release of the tag: ${CommandLine.display(commands.create)}`) : Effect.flatMap(release, (held) => spawn(held.trim() === name ? commands.upload : commands.create, { cwd }));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
