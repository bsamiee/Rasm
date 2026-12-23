import { assert, it, layer } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { ChatDispatchError } from '@rasm/chat/errors';
import { FollowUp } from '@rasm/chat/follow-up';
import { Duration, Effect, ErrorReporter, Layer, Schema } from 'effect';
import { Chat, ChatError, ChatInteraction, ChatTest } from 'effect/chat';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const command = ChatInteraction.command('review', { description: 'Review a document' });
const commands = ChatInteraction.group(command).toLayer({ review: (event) => Effect.succeed(ChatInteraction.defer(event, { visibility: 'public' })) });
const interactionLayer = commands.pipe(Layer.provideMerge(ChatInteraction.layer()));

const defer = Effect.gen(function* () {
    const fake = yield* ChatTest.ChatTest;
    const thread = yield* fake.makeThread();
    const commandEvent = yield* fake.command(thread, 'review', { userId: 'reviewer', text: 'summary' });
    const deferral = yield* fake.interact(commandEvent);
    return yield* Schema.decodeUnknownEffect(ChatInteraction.Defer)(deferral);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'fails with Unsupported when the platform descriptor declares no follow-up age limit',
    Effect.fnUntraced(
        function* () {
            const failure = yield* Effect.flip(FollowUp.track(yield* defer));
            assertInstanceOf(failure, ChatError.ChatError);
            assert.strictEqual(failure.op, 'trackDeferred');
            assert.deepStrictEqual(failure.reason, new ChatError.Unsupported({ capability: 'commands' }));
        },
        Effect.provide(Layer.merge(ChatTest.layer({ limits: { followUpAge: undefined } }), interactionLayer)),
    ),
);

layer(Layer.merge(ChatTest.layer({ limits: { followUpAge: Duration.seconds(5) } }), interactionLayer), { buildPerTest: true })('FollowUp', (methods) => {
    methods.effect(
        'redacts a command deferral, keeping only addressing and visibility for diagnostics',
        Effect.fnUntraced(function* () {
            const deferred = yield* defer;
            const tracked = yield* FollowUp.track(deferred);
            assert.deepStrictEqual(tracked.summary, { id: 'review', platform: 'test', threadId: deferred.command.thread.id, userId: 'reviewer', visibility: 'public' });
            assert.deepStrictEqual(tracked.toJSON(), { ...tracked.summary, createdAt: '1970-01-01T00:00:00.000Z', followUpAge: '5s' });
        }),
    );

    methods.effect.each([
        { elapsed: 4999, remaining: 1 },
        { elapsed: 5000, remaining: 0 },
        { elapsed: 6000, remaining: 0 },
    ])(
        'leaves $remaining ms of a 5-second age limit after $elapsed ms',
        Effect.fnUntraced(function* ({ elapsed, remaining }) {
            const tracked = yield* FollowUp.track(yield* defer);
            yield* TestClock.adjust(elapsed);
            assert.strictEqual(Duration.toMillis(yield* tracked.remaining), remaining);
        }),
    );

    methods.effect(
        'delivers only the first of several follow-ups sent just before expiry',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const tracked = yield* FollowUp.track(yield* defer);
            yield* TestClock.adjust('4999 millis');
            const sent = yield* Effect.forEach(['complete', 'duplicate'], (markdown) => tracked.followUp({ markdown }), { concurrency: 'unbounded' });
            assert.deepStrictEqual([...sent, yield* tracked.followUp({ markdown: 'later' })], [true, false, false]);
            assert.isTrue(yield* tracked.isConsumed);
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'followUp').map(({ markdown, outcome }) => ({ markdown, outcome })),
                [{ markdown: 'complete', outcome: 'ok' }],
            );
        }),
    );

    methods.effect(
        'refuses a follow-up at its age limit before any adapter write',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const tracked = yield* FollowUp.track(yield* defer);
            yield* TestClock.adjust('5 seconds');
            const failure = yield* Effect.flip(tracked.followUp({ markdown: 'late' }));
            assertInstanceOf(failure, ChatDispatchError);
            assert.deepStrictEqual(failure.reason, { _tag: 'FollowUpExpired', command: 'review', age: Duration.seconds(5), limit: Duration.seconds(5) });
            assert.strictEqual(failure.subject, 'test:review');
            assert.strictEqual(failure[ErrorReporter.severity], 'Warn');
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'followUp'),
                [],
            );
        }),
    );

    methods.effect.each([
        { reason: new ChatError.Forbidden({ detail: 'denied' }), consumed: false, second: true, writes: ['Forbidden', 'ok'] },
        { reason: new ChatError.Transport({ retry: 'uncertain' }), consumed: true, second: false, writes: ['Transport'] },
    ])(
        'retains the consumed state only when the $reason._tag write may have landed',
        Effect.fnUntraced(function* ({ reason, consumed, second, writes }) {
            const fake = yield* ChatTest.ChatTest;
            const tracked = yield* FollowUp.track(yield* defer);
            yield* fake.failNext('followUp', reason);
            const failed = yield* Effect.flip(tracked.followUp({ markdown: 'first' }).pipe(Chat.withoutRetries));
            assertInstanceOf(failed, ChatError.ChatError);
            assert.deepStrictEqual(failed.reason, reason);
            assert.strictEqual(yield* tracked.isConsumed, consumed);
            assert.strictEqual(yield* tracked.followUp({ markdown: 'retry' }), second);
            assert.deepStrictEqual(
                (yield* fake.calls).filter(({ op }) => op === 'followUp').map(({ outcome }) => outcome),
                writes,
            );
        }),
    );
});
