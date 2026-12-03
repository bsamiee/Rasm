import { Console, Effect, Option, Record, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { executor, spawn } from '#/runtime';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({ dryRun: Schema.Boolean.annotate({ description: 'Prints what the run uploads and uploads nothing, as NX_DRY_RUN=true does' }).pipe(Schema.optionalKey) }).annotate({
        title: 'Attach',
        description:
            "Uploads the files a project's packaging targets wrote to the GitHub release of the project's tag at the checked-out commit through gh release upload --clobber, or where GitHub holds no release of that tag, which gh api graphql reads, creates it with those files through gh release create --verify-tag, the tag nx release made from release.releaseTag.pattern or one made by hand, fails where that read fails, and uploads nothing where HEAD holds no tag of the project, a dry run previewing every project",
    }),
    function* ({ dryRun, __unparsed__: words }, { files, root: cwd, tag }) {
        const [released, packed] = yield* Effect.all([tag, files]);
        const name = Option.match(released, { onNone: () => '<tag>', onSome: Struct.get('tag') });
        const commands = Record.map({ upload: '--clobber', create: '--verify-tag' }, (flag, verb) => ['gh', 'release', verb, name, flag, ...packed, ...words] as const);
        const release = spawn(['gh', 'api', 'graphql', '-F', `query={ repository(owner: "{owner}", name: "{repo}") { release(tagName: ${JSON.stringify(name)}) { tagName } } }`, '--jq', '.data.repository.release.tagName'], { cwd });
        yield* dryRun ? Console.log(`Would run ${CommandLine.display(commands.upload)}, or ${CommandLine.display(commands.create)} where GitHub holds no release of the tag`) : Effect.flatMap(release, (held) => spawn(held.trim() === name ? commands.upload : commands.create, { cwd }));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
