import { relative } from 'node:path';
import type { ExecutorContext } from '@nx/devkit';
import { getExecutorInformation, parseExecutor } from '@nx/devkit/internal';
import { Array, Cause, Effect, Schema, Stream } from 'effect';
import { combineOptionsForExecutor } from 'nx/src/devkit-internals';
import { ExecutorCommand } from '#/command';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Record(Schema.String, Schema.Unknown);

class ExecutorStep extends Schema.Opaque<ExecutorStep>()(Schema.Struct({ executor: Schema.NonEmptyString, options: Options.pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))), forwardAllArgs: Schema.optionalKey(Schema.Boolean) })) {
    static readonly run = Effect.fnUntraced(function* (stated: ExecutorStep, { context, dryRun, __unparsed__ }: { readonly context: ExecutorContext; readonly dryRun: boolean; readonly __unparsed__: readonly string[] }) {
        const [provider, name] = parseExecutor(stated.executor);
        const { implementationFactory, schema } = getExecutorInformation(provider, name, context.root, context.projectsConfigurations.projects);
        const combined = yield* decodeStepOptions(combineOptionsForExecutor(dryRun ? { dryRun: true } : {}, undefined, { options: stated.options }, schema, context.projectName ?? null, relative(context.root, context.cwd), context.isVerbose));
        const forwarded = (stated.forwardAllArgs ?? true) && Array.isReadonlyArrayNonEmpty(__unparsed__) ? { ...combined, __unparsed__ } : combined;
        const failed = (cause?: unknown) => new Cause.UnknownError(cause, `${stated.executor} failed for ${context.projectName ?? context.root}`);
        const outcomes = yield* Effect.try({
            try: () => {
                const produced = implementationFactory()(forwarded, { ...context, target: { ...context.target, executor: stated.executor, options: forwarded } });
                return Symbol.asyncIterator in produced ? Stream.fromAsyncIterable(produced, failed) : Stream.fromEffect(Effect.tryPromise({ try: () => produced, catch: failed }));
            },
            catch: failed,
        }).pipe(Stream.unwrap, Stream.runCollect);
        return outcomes.every(({ success }) => success) ? undefined : yield* failed();
    });
    static readonly Entry = Schema.Union([ExecutorCommand.Entry, ExecutorStep]);
    static readonly perform = Effect.fnUntraced(function* (entry: ExecutorCommand | ExecutorStep, options: Parameters<typeof ExecutorCommand.run>[1] & Parameters<typeof ExecutorStep.run>[1]) {
        return yield* isStep(entry) ? ExecutorStep.run(entry, options) : Effect.asVoid(ExecutorCommand.run(entry, options));
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStepOptions = Schema.decodeUnknownEffect(Options);
const isStep = Schema.is(ExecutorStep);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExecutorStep };
