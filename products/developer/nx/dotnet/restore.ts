import { type ExecutorContext, type ProjectGraphProjectNode, readTargetOptions, runExecutor } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { TaskRecord } from '@rasm/nx/executors/remote/record';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, Effect, FileSystem, Option, Schema, Stream, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const targetOf = Schema.decodeUnknownOption(Schema.Struct(Struct.Record(['project', 'target'], Schema.NonEmptyString)));
const restore = Effect.fnUntraced(function* (context: ExecutorContext, tasks: readonly { readonly project: ProjectGraphProjectNode; readonly id?: string }[]) {
    const fs = yield* FileSystem.FileSystem;
    const request = yield* Config.option(Config.NonEmptyString(TaskRecord.invocation));
    const targets = tasks.flatMap(({ project, id }) =>
        Option.toArray(targetOf(project.data.metadata?.['nuget'])).map((owner) => {
            const configuration = id === undefined ? context.configurationName : (context.taskGraph?.tasks[id]?.target.configuration ?? context.configurationName);
            const configured = context.projectGraph.nodes[owner.project]?.data.targets?.[owner.target]?.configurations;
            return { ...owner, ...(configuration !== undefined && Object.hasOwn(configured ?? {}, configuration) && { configuration }) };
        }),
    );
    yield* Effect.forEach(
        Array.dedupeWith(targets, (left, right) => left.project === right.project && left.target === right.target && left.configuration === right.configuration),
        Effect.fnUntraced(function* (target) {
            const lock = NxWorkspace.dataDirectory(context.root, 'msbuild', 'restore', `${hashObject(Struct.pick(target, ['project', 'target']))}.lock`);
            const file = NxWorkspace.dataDirectory(context.root, 'msbuild', 'restore', hashObject(target));
            const key = Option.map(request, (invocation) => hashObject({ invocation, target, options: readTargetOptions<unknown>(target, context) }));
            yield* Runtime.hold(lock);
            const previous = yield* fs.readFileString(file).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));
            const failed = (cause: unknown) => new Cause.UnknownError(cause, `Restoring ${target.project}`);
            yield* Option.exists(key, (identity) => identity === previous)
                ? Effect.void
                : Effect.tryPromise({ try: () => runExecutor(target, {}, context), catch: failed }).pipe(
                      Effect.flatMap((results) => Stream.runCollect(Stream.fromAsyncIterable(results, failed))),
                      Effect.filterOrFail(
                          (results) => results.length > 0 && results.every(Struct.get('success')),
                          () => new Cause.UnknownError(target, `Restore failed for ${target.project}`),
                      ),
                      Effect.andThen(Option.match(key, { onNone: () => Effect.void, onSome: (identity) => fs.writeFileString(file, identity) })),
                  );
        }, Effect.scoped),
        { discard: true },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { restore };
