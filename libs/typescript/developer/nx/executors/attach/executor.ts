import { Console, Effect, Option, Record, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { deliver } from '#/deliver';
import { DryRun, spawn, UnparsedArguments } from '#/runtime';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = deliver(
    Schema.Struct({ ...DryRun.fields, __unparsed__: UnparsedArguments }).annotate({
        title: 'Attach',
        description:
            "Uploads the files a project's packaging targets wrote to the GitHub release of the project's tag at the checked-out commit through gh release upload --clobber, or where GitHub holds no release of that tag, which gh api graphql reads, creates it with those files through gh release create --verify-tag, the tag nx release made from release.releaseTag.pattern or one made by hand, fails where that read fails, and uploads nothing where HEAD holds no tag of the project, a dry run previewing every project",
    }),
    function* ({ dryRun, tag, __unparsed__: words }, { files, root: cwd }) {
        const packed = yield* files;
        const name = Option.match(tag, { onNone: () => '<tag>', onSome: Struct.get('tag') });
        const commands = Record.map({ upload: '--clobber', create: '--verify-tag' }, (flag, verb) => ['gh', 'release', verb, name, flag, ...packed, ...words] as const);
        const release = spawn(['gh', 'api', 'graphql', '-F', `query={ repository(owner: "{owner}", name: "{repo}") { release(tagName: ${JSON.stringify(name)}) { tagName } } }`, '--jq', '.data.repository.release.tagName'], { cwd });
        yield* dryRun ? Console.log(`Would run ${CommandLine.display(commands.upload)}, or ${CommandLine.display(commands.create)} where GitHub holds no release of the tag`) : Effect.flatMap(release, (held) => spawn(held.trim() === name ? commands.upload : commands.create, { cwd }));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
