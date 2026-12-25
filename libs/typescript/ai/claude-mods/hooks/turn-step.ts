import type { Args, Chunk, Frozen, Matcher, On, StreamNext, TurnStepResult } from 'claude-code';
import { Array, type Cause, Channel, Effect, type Option, Schema } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { streamHook } from '#/hooks/stream';
import type { Mod } from '#/mod';

// --- [TYPES] ---------------------------------------------------------------------------

type Step = Frozen<Args<'turn.step'>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeInput = Schema.encodeUnknownEffect(Schema.fromJsonString(Schema.Json));

const reply = ({ turnId, index }: Step, { answer = '', toolUses = [] }: Partial<Pick<TurnStepResult, 'answer' | 'toolUses'>>) =>
    Channel.unwrap(
        Effect.gen(function* () {
            const random = yield* SecureRandom.SecureRandom;
            const text = answer === '' ? [] : [{ kind: 'text', index: 0, text: answer } as const];
            const calls = yield* Effect.forEach(
                toolUses,
                Effect.fnUntraced(function* ({ name, input = {} }, position) {
                    const id = `toolu_${(yield* random.uuidV7()).replaceAll('-', '')}`;
                    return [{ kind: 'tool', index: text.length + position, id, name } as const, { kind: 'input', index: text.length + position, json: yield* encodeInput(input) } as const];
                }),
            );
            const stop = { stopReason: Array.isReadonlyArrayNonEmpty(toolUses) ? 'tool_use' : 'end_turn', usage: null } as const;
            return Channel.fromIterable(
                (function* (): Generator<Chunk<'turn.step'>, TurnStepResult> {
                    yield* [...text, ...calls.flat(), { kind: 'stop', ...stop }];
                    return { turnId, index, answer, toolUses, ...stop };
                })(),
            );
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const hookTurnStep = <A, S>(
    on: On,
    matcher: Matcher<Args<'turn.step'>>,
    mod: Mod<A, S>,
    body: (
        e: Step,
        next: Pick<StreamNext<'turn.step'>, 'budget' | 'origin' | 'signal'> & { readonly proceed: (input: Step) => Channel.Channel<Chunk<'turn.step'>, Cause.UnknownError, TurnStepResult>; readonly reply: (result: Parameters<typeof reply>[1]) => ReturnType<typeof reply> },
    ) => Effect.Effect<Option.Option<Channel.Channel<Chunk<'turn.step'>, object, TurnStepResult, unknown, unknown, unknown, Mod<A, S>['Services']>>, object, Mod<A, S>['Services']>,
): void => {
    on('turn.step', matcher, async function* ($, e, next) {
        return yield* streamHook($, mod, e, next, (proceed) =>
            body(e, {
                get budget() {
                    return next.budget;
                },
                origin: next.origin,
                signal: next.signal,
                proceed,
                reply: (result) => reply(e, result),
            }),
        );
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { hookTurnStep };
