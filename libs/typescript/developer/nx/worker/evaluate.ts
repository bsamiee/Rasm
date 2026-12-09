import { join } from 'node:path';
import { env } from 'node:process';
import { Array, Effect, Predicate, Record, Schema } from 'effect';
import { Evaluator } from '#/worker/evaluator';
import { Inputs } from '#/workspace/inputs';
import { paths } from '#/workspace/paths';

// --- [COMPOSITION] ---------------------------------------------------------------------

const evaluate = Object.assign(
    Effect.fnUntraced(function* <S extends Schema.Decoder<object>>({
        worker,
        reply,
        task = {},
        fresh = false,
        source,
    }: {
        readonly worker: string;
        readonly reply: S;
        readonly task?: Record.ReadonlyRecord<string, unknown>;
        readonly fresh?: boolean;
        readonly source?: { readonly workspaceRoot: string; readonly file: string };
    }) {
        const call = Evaluator.use((run) => run({ worker, env: Record.filter(env, Predicate.isString), task, ...(source !== undefined && { source: { workspaceRoot: source.workspaceRoot, entry: join(source.workspaceRoot, source.file) } }) }));
        const answer = yield* fresh ? Effect.provide(call, Evaluator.layer({ size: 1 })) : Effect.provideContext(call, yield* Evaluator.pooled.contextEffect);
        const decoded = yield* Schema.decodeUnknownEffect(reply)(answer.value);
        return { ...decoded, loaded: source === undefined ? Array.empty<string>() : Array.dedupe([source.file, ...answer.loaded.map((at) => paths.relativize(source.workspaceRoot, at))]).filter(paths.isWorkspacePath) };
    }),
    { configInputs: Inputs.config, findPackages: Inputs.packages },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
