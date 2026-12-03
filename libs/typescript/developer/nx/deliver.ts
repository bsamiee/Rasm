import { Cause, Effect, Function, Option, Record, type Schema } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { getLatestGitTagForPattern, sanitizeProjectNameForGitTag } from 'nx/src/command-line/release/utils/git';
import { executor, spawned } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const deliver = <S extends Schema.Decoder<unknown> & { readonly Type: { readonly dryRun: boolean; readonly __unparsed__: readonly string[] } }>(
    options: S,
    body: (stated: S['Type'], context: Parameters<Parameters<typeof executor>[1]>[1] & { readonly tag: Option.Option<NonNullable<Awaited<ReturnType<typeof getLatestGitTagForPattern>>>> }) => ReturnType<Parameters<typeof executor<S, void>>[1]>,
) => {
    const delivered = Effect.fnUntraced(body);
    return executor(options, function* (stated, context) {
        const { project, projectGraph, nxJsonConfiguration, root } = context;
        const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release));
        const group = error === null ? Record.findFirst(nxReleaseConfig?.groups ?? {}, ({ projects }) => projects.includes(project.name)) : yield* new Cause.UnknownError(error, `nx.json release does not read: ${error.code}`);
        const tags = yield* spawned(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', '--points-at', 'HEAD'], { cwd: root });
        const latest = Option.map(group, ([releaseGroupName, { releaseTag }]) => Effect.promise(() => getLatestGitTagForPattern(releaseTag.pattern, { projectName: sanitizeProjectNameForGitTag(project.name), releaseGroupName }, Function.constant(Promise.resolve(tags.split('\n'))), releaseTag)));
        const tag = Option.flatMap(yield* Effect.transposeOption(latest), Option.fromNullishOr);
        yield* stated.dryRun || Option.isSome(tag) ? delivered({ ...stated, __unparsed__: stated.__unparsed__.filter((word) => !/^--(?:no-)?dry-?run(?:=|$)/iu.test(word)) }, { ...context, tag }) : Effect.annotateLogs(Effect.logInfo('untagged'), { project: project.name });
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { deliver };
