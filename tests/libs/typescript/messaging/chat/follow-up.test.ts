import { assert, it } from '@effect/vitest';
import { ChatDispatchError } from '@rasm/chat/errors';
import { FollowUp } from '@rasm/chat/follow-up';
import { Duration, Effect, Layer, Schema } from 'effect';
import { Chat, ChatError, ChatInteraction, ChatTest } from 'effect/chat';
import { TestClock } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const command = ChatInteraction.command('review', { description: 'Review a document' });
const commands = ChatInteraction.group(command).toLayer({ review: (event) => Effect.succeed(ChatInteraction.defer(event, { visibility: 'public' })) });
const deferredLayer = Layer.merge(ChatTest.layer({ limits: { followUpAge: Duration.seconds(5) } }), commands.pipe(Layer.provideMerge(ChatInteraction.layer())));

const defer = Effect.gen(function* () {
    const fake = yield* ChatTest.ChatTest;
    const thread = yield* fake.makeThread();
    const commandEvent = yield* fake.command(thread, 'review', { userId: 'reviewer', text: 'summary' });
    const deferral = yield* fake.interact(commandEvent);
    return yield* Schema.decodeUnknownEffect(ChatInteraction.Defer)(deferral);
});

it.effect(
    'redacts a command deferral, keeping only addressing and visibility for diagnostics',
    Effect.fnUntraced(function* () {
        const deferred = yield* defer;
        const tracked = yield* FollowUp.track(deferred);
        assert.deepStrictEqual(tracked.summary, { id: 'review', platform: 'test', threadId: deferred.command.thread.id, userId: 'reviewer', visibility: 'public' });
        assert.deepStrictEqual(tracked.toJSON(), { ...tracked.summary, createdAt: '1970-01-01T00:00:00.000Z', followUpAge: '5s' });
    }, Effect.provide(deferredLayer)),
);

it.effect(
    'delivers one follow-up just before expiry and never delivers a duplicate',
    Effect.fnUntraced(function* () {
        const fake = yield* ChatTest.ChatTest;
        const tracked = yield* FollowUp.track(yield* defer);
        yield* TestClock.adjust('4999 millis');
        assert.strictEqual(Duration.toMillis(yield* tracked.remaining), 1);
        assert.isTrue(yield* tracked.followUp({ markdown: 'complete' }));
        assert.isTrue(yield* tracked.isConsumed);
        assert.isFalse(yield* tracked.followUp({ markdown: 'duplicate' }));
        assert.deepStrictEqual(
            (yield* fake.calls).filter(({ op }) => op === 'followUp').map(({ markdown, outcome }) => ({ markdown, outcome })),
            [{ markdown: 'complete', outcome: 'ok' }],
        );
    }, Effect.provide(deferredLayer)),
);

it.effect(
    'refuses a follow-up at its age limit before any adapter write',
    Effect.fnUntraced(function* () {
        const fake = yield* ChatTest.ChatTest;
        const tracked = yield* FollowUp.track(yield* defer);
        yield* TestClock.adjust('5 seconds');
        assert.strictEqual(Duration.toMillis(yield* tracked.remaining), 0);
        const failure = yield* Effect.flip(tracked.followUp({ markdown: 'late' }));
        assert.instanceOf(failure, ChatDispatchError);
        assert.strictEqual(failure.reason._tag, 'FollowUpExpired');
        assert.deepStrictEqual(
            (yield* fake.calls).filter(({ op }) => op === 'followUp'),
            [],
        );
    }, Effect.provide(deferredLayer)),
);

it.effect.each([
    { reason: new ChatError.Forbidden({ detail: 'denied' }), consumed: false, second: true, writes: ['Forbidden', 'ok'] },
    { reason: new ChatError.Transport({ retry: 'uncertain' }), consumed: true, second: false, writes: ['Transport'] },
])(
    'retains the consumed state only when the $reason._tag write may have landed',
    Effect.fnUntraced(function* ({ reason, consumed, second, writes }) {
        const fake = yield* ChatTest.ChatTest;
        const tracked = yield* FollowUp.track(yield* defer);
        yield* fake.failNext('followUp', reason);
        const failed = yield* Effect.flip(tracked.followUp({ markdown: 'first' }).pipe(Chat.withoutRetries));
        assert.instanceOf(failed, ChatError.ChatError);
        assert.strictEqual(failed.reason._tag, reason._tag);
        assert.strictEqual(yield* tracked.isConsumed, consumed);
        assert.strictEqual(yield* tracked.followUp({ markdown: 'retry' }), second);
        assert.deepStrictEqual(
            (yield* fake.calls).filter(({ op }) => op === 'followUp').map(({ outcome }) => outcome),
            writes,
        );
    }, Effect.provide(deferredLayer)),
);
