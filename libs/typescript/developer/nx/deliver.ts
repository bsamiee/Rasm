import { Array, Cause, Console, Effect, Function, Option, Predicate, Record, type Schema } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { type GitTagAndVersion, getLatestGitTagForPattern, sanitizeProjectNameForGitTag } from 'nx/src/command-line/release/utils/git';
import { executor, spawned } from '#/runtime';

// --- [OPERATIONS] ----------------------------------------------------------------------

const deliver = <S extends Schema.Decoder<{ readonly dryRun: boolean; readonly __unparsed__: readonly string[] }>>(options: S, body: Parameters<typeof executor<Schema.Decoder<S['Type'] & { readonly tag: Option.Option<GitTagAndVersion> }>>>[1]) =>
    executor(options, function* (stated, context) {
        const { project, projectGraph, nxJsonConfiguration, root } = context;
        const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release));
        const groups = error === null ? Record.toEntries(nxReleaseConfig?.groups ?? {}) : yield* new Cause.UnknownError(error, `nx.json release does not read: ${error.code}`);
        const tags = yield* spawned(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', '--points-at', 'HEAD'], { cwd: root });
        const latest = yield* Effect.forEach(
            groups.filter(([, { projects }]) => projects.includes(project.name)),
            ([releaseGroupName, { releaseTag }]) => Effect.promise(() => getLatestGitTagForPattern(releaseTag.pattern, { projectName: sanitizeProjectNameForGitTag(project.name), releaseGroupName }, Function.constant(Promise.resolve(tags.split('\n'))), releaseTag)),
        );
        const tag = Array.findFirst(latest, Predicate.isNotNull);
        const words = stated.__unparsed__.filter((word) => !/^--(?:no-)?dry-?run(?:=|$)/iu.test(word));
        yield* stated.dryRun || Option.isSome(tag) ? Effect.fnUntraced(body)({ ...stated, __unparsed__: words, tag }, context) : Console.log(`Skipped ${project.name}: HEAD holds no tag of it`);
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { deliver };
