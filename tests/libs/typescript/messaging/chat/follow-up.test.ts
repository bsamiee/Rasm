import { format, inspect } from 'node:util';
import { assert, it, layer } from '@effect/vitest';
import { FollowUp } from '@rasm/chat/follow-up';
import { Cause, Duration, Effect, Formatter, Layer, Logger, Schema } from 'effect';
import { Chat, ChatError, ChatInteraction, ChatTest } from 'effect/chat';
import { TestClock, TestConsole } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const commands = ChatInteraction.group(ChatInteraction.command('review', { description: 'Review a document' }))
    .toLayer({ review: (event) => Effect.succeed(ChatInteraction.defer(event, { visibility: 'public' })) })
    .pipe(Layer.provideMerge(ChatInteraction.layer()));

const defer = Effect.gen(function* () {
    const fake = yield* ChatTest.ChatTest;
    const reply = yield* fake.interact(yield* fake.command(yield* fake.makeThread(), 'review', { userId: 'reviewer', text: 'summary' }));
    return yield* Effect.flatMap(Schema.decodeUnknownEffect(ChatInteraction.Defer)(reply), FollowUp.create);
});

const logged = (logger: Logger.Logger<unknown, unknown>) => (value: unknown) =>
    Effect.logError('Follow-up expired', value, Cause.fail(value)).pipe(
        Effect.provide(Logger.layer([logger])),
        Effect.andThen(Effect.all([TestConsole.logLines, TestConsole.errorLines])),
        Effect.map((lines) => inspect(lines, { depth: null })),
    );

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
            const decodedFollowUp = yield* Effect.flatMap(Schema.encodeEffect(codec)(followUp), Schema.decodeEffect(codec));
            assert.deepStrictEqual(yield* decodedFollowUp.timeRemaining(), Duration.millis(1));
            const sendResults = yield* Effect.forEach(['complete', 'duplicate'], (markdown) => decodedFollowUp.send({ markdown }), { concurrency: 'unbounded' });
            assert.deepStrictEqual([sendResults, yield* outcomes], [[true, false], ['ok']]);
            yield* TestClock.adjust('1 minute');
            assert.deepStrictEqual(yield* decodedFollowUp.timeRemaining(), Duration.zero);
        }),
    );

    methods.effect.each([
        { reason: new ChatError.TooLarge({ subject: 'text' }), again: true, expectedOutcomes: ['TooLarge', 'ok'] },
        { reason: new ChatError.Transport({ retry: 'uncertain' }), again: false, expectedOutcomes: ['Transport'] },
    ])(
        'may answer again after $reason._tag: $again',
        Effect.fnUntraced(function* ({ reason, again, expectedOutcomes }) {
            const followUp = yield* defer;
            yield* ChatTest.ChatTest.use(({ failNext }) => failNext('followUp', reason));
            const failure = yield* followUp.send({ markdown: 'first' }).pipe(Chat.withoutRetries, Effect.flip);
            assert.deepStrictEqual([failure.reason, yield* followUp.send({ markdown: 'second' }), yield* outcomes], [reason, again, expectedOutcomes]);
        }),
    );

    methods.effect.each<{ readonly printer: string; readonly print: (value: unknown) => Effect.Effect<string> }>([
        { printer: 'Logger.consoleLogFmt', print: logged(Logger.consoleLogFmt) },
        { printer: 'Logger.consolePretty', print: logged(Logger.consolePretty()) },
        { printer: 'Logger.consoleJson', print: logged(Logger.consoleJson) },
        { printer: 'Logger.consoleStructured', print: logged(Logger.consoleStructured) },
        { printer: 'Cause.pretty', print: (value) => Effect.succeed(Cause.pretty(Cause.fail(value))) },
        { printer: 'Formatter.format', print: (value) => Effect.succeed(Formatter.format(value)) },
        { printer: 'format %j', print: (value) => Effect.succeed(format('%j', value)) },
        { printer: 'format %s', print: (value) => Effect.succeed(format('%s', value)) },
        { printer: 'inspect', print: (value) => Effect.succeed(inspect(value, { depth: null, showHidden: true })) },
    ])(
        'names its command through $printer and hides the text and credential in it',
        Effect.fnUntraced(function* ({ print }) {
            const fake = yield* ChatTest.ChatTest;
            const command = yield* fake.command(yield* fake.makeThread(), 'review', { userId: 'reviewer', text: 'salary list' });
            const printed = yield* Effect.flatMap(FollowUp.create(ChatInteraction.defer({ ...command, raw: { token: 'aW50ZXJhY3Rpb24' } })), print);
            assert.deepStrictEqual(
                ['review', 'reviewer', 'salary list', 'aW50ZXJhY3Rpb24'].map((text) => printed.includes(text)),
                [true, true, false, false],
                printed,
            );
        }),
    );
});
