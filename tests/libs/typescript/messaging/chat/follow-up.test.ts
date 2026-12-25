import { assert, it, layer } from '@effect/vitest';
import { FollowUp } from '@rasm/chat/follow-up';
import { Duration, Effect, Layer, Schema } from 'effect';
import { Chat, ChatError, ChatInteraction, ChatTest } from 'effect/chat';
import { TestClock } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const commands = ChatInteraction.group(ChatInteraction.command('review', { description: 'Review a document' }))
    .toLayer({ review: (event) => Effect.succeed(ChatInteraction.defer(event, { visibility: 'public' })) })
    .pipe(Layer.provideMerge(ChatInteraction.layer()));

const defer = Effect.gen(function* () {
    const fake = yield* ChatTest.ChatTest;
    const reply = yield* fake.interact(yield* fake.command(yield* fake.makeThread(), 'review', { userId: 'reviewer', text: 'summary' }));
    return yield* Effect.flatMap(Schema.decodeUnknownEffect(ChatInteraction.Defer)(reply), FollowUp.of);
});
const outcomes = ChatTest.ChatTest.use(({ calls }) => Effect.map(calls, (all) => all.filter(({ op }) => op === 'followUp').map(({ outcome }) => outcome)));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'refuses a deferral on a platform that takes no follow-up',
    Effect.fnUntraced(
        function* () {
            const failure = yield* Effect.flip(defer);
            assert.deepStrictEqual(failure, new ChatError.ChatError({ platform: 'test', op: 'followUp', reason: new ChatError.Unsupported({ capability: 'commands' }) }));
        },
        Effect.provide(Layer.merge(ChatTest.layer({ limits: { followUpAge: undefined } }), commands)),
    ),
);

layer(Layer.merge(ChatTest.layer({ limits: { followUpAge: Duration.seconds(5) } }), commands), { buildPerTest: true })('FollowUp', (methods) => {
    methods.effect(
        'answers once of several sent at the last moment, from a deferral that went through a queue',
        Effect.fnUntraced(function* () {
            const followUp = yield* defer;
            yield* TestClock.adjust('4999 millis');
            const codec = Schema.fromJsonString(Schema.toCodecJson(FollowUp));
            const received = yield* Effect.flatMap(Schema.encodeEffect(codec)(followUp), Schema.decodeEffect(codec));
            assert.deepStrictEqual(yield* received.remaining(), Duration.millis(1));
            const sent = yield* Effect.forEach(['complete', 'duplicate'], (markdown) => received.send({ markdown }), { concurrency: 'unbounded' });
            assert.deepStrictEqual([sent, yield* outcomes], [[true, false], ['ok']]);
            yield* TestClock.adjust('1 minute');
            assert.deepStrictEqual(yield* received.remaining(), Duration.zero);
        }),
    );

    methods.effect.each([
        { reason: new ChatError.TooLarge({ subject: 'text' }), again: true, sent: ['TooLarge', 'ok'] },
        { reason: new ChatError.Transport({ retry: 'uncertain' }), again: false, sent: ['Transport'] },
    ])(
        'may answer again after $reason._tag: $again',
        Effect.fnUntraced(function* ({ reason, again, sent }) {
            const followUp = yield* defer;
            yield* ChatTest.ChatTest.use(({ failNext }) => failNext('followUp', reason));
            const failure = yield* followUp.send({ markdown: 'first' }).pipe(Chat.withoutRetries, Effect.flip);
            assert.deepStrictEqual([failure.reason, yield* followUp.send({ markdown: 'second' }), yield* outcomes], [reason, again, sent]);
        }),
    );

    methods.effect(
        'keeps the text and credential of its command out of a log',
        Effect.fnUntraced(function* () {
            const followUp = yield* defer;
            assert.deepStrictEqual(followUp.toJSON(), { command: 'review', thread: followUp.deferred.command.thread, userId: 'reviewer', visibility: 'public', expiresAt: '1970-01-01T00:00:05.000Z' });
        }),
    );
});
