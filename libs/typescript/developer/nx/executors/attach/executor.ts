import { Console, Effect, Option, Record, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { deliver } from '#/deliver';
import { Dry, spawned, Words } from '#/runtime';

// --- [CONSTANTS] -----------------------------------------------------------------------

const QUERY = 'query($owner: String!, $name: String!, $tag: String!) { repository(owner: $owner, name: $name) { release(tagName: $tag) { tagName } } }';

// --- [MODELS] --------------------------------------------------------------------------

const Attach = Dry.mapFields(Struct.assign({ __unparsed__: Words })).annotate({
    title: 'Attach',
    description:
        "Uploads the files a project's packaging targets wrote to the GitHub release of the project's tag at the checked-out commit through gh release upload --clobber, or where GitHub holds no release of that tag, which gh api graphql reads, creates it with those files through gh release create --verify-tag, the tag nx release made from release.releaseTag.pattern or one made by hand, fails where that read fails, and uploads nothing where HEAD holds no tag of the project, a dry run previewing every project",
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = deliver(Attach, function* ({ dryRun, __unparsed__: words }, { files, root: cwd, tag }) {
    const packed = yield* files;
    const name = Option.match(tag, { onNone: () => '<tag>', onSome: Struct.get('tag') });
    const commands = Record.map({ upload: '--clobber', create: '--verify-tag' }, (flag, verb) => ['gh', 'release', verb, name, flag, ...packed, ...words] as const);
    const release = spawned(['gh', 'api', 'graphql', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `tag=${name}`, '-f', `query=${QUERY}`, '--jq', '.data.repository.release.tagName'], { cwd });
    yield* dryRun ? Console.log(`Would run ${CommandLine.display(commands.upload)}, or ${CommandLine.display(commands.create)} where GitHub holds no release of the tag`) : Effect.flatMap(release, (held) => spawned(held.trim() === name ? commands.upload : commands.create, { cwd }));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Attach, execute };
