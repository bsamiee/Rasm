import { join } from 'node:path';
import { type ExecutorContext, type ProjectGraphProjectNode, runExecutor } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, Effect, FileSystem, Option, Schema, Stream, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const targetOf = Schema.decodeUnknownOption(Schema.Struct(Struct.Record(['project', 'target'], Schema.NonEmptyString)));
const restore = Effect.fnUntraced(function* (context: ExecutorContext, tasks: readonly { readonly project: ProjectGraphProjectNode; readonly id?: string }[]) {
    const fs = yield* FileSystem.FileSystem;
    const invocation = yield* Config.option(Config.NonEmptyString(NxWorkspace.invocation));
    const directory = NxWorkspace.dataDirectory(context.root, 'msbuild', 'restore');
    const targets = tasks.flatMap(({ project, id = '' }) =>
        Option.toArray(targetOf(project.data.metadata?.['nuget'])).map((owner) => {
            const configuration = context.taskGraph?.tasks[id]?.target.configuration ?? context.configurationName ?? '';
            const target = Object.hasOwn(context.projectGraph.nodes[owner.project]?.data.targets?.[owner.target]?.configurations ?? {}, configuration) ? { ...owner, configuration } : owner;
            return { target, stamp: join(directory, hashObject(target)), lock: join(directory, `${hashObject(owner)}.lock`) };
        }),
    );
    yield* Effect.forEach(
        Array.dedupeWith(targets, (left, right) => left.stamp === right.stamp),
        Effect.fnUntraced(function* ({ target, stamp, lock }) {
            yield* Runtime.hold(lock);
            const failed = (cause: unknown) => new Cause.UnknownError(cause, `Restore failed for ${target.project}`);
            const run = Effect.tryPromise({ try: () => runExecutor(target, {}, context), catch: failed }).pipe(
                Effect.flatMap((results) => Stream.runCollect(Stream.fromAsyncIterable(results, failed))),
                Effect.filterOrFail((results) => results.length > 0 && results.every(Struct.get('success')), failed),
                Effect.andThen(Option.match(invocation, { onNone: () => Effect.void, onSome: (id) => fs.writeFileString(stamp, id) })),
            );
            yield* Effect.when(
                run,
                Effect.map(NxWorkspace.read(stamp), (held) => !Option.exists(invocation, (id) => Option.contains(held, id))),
            );
        }, Effect.scoped),
        { discard: true },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { restore };
