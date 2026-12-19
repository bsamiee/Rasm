import { assert, layer } from '@effect/vitest';
import { Ingress } from '@rasm/chat/ingress';
import { Array, Cause, Chunk, Effect, Exit, Fiber, Logger, Metric, MutableRef, Ref, References } from 'effect';
import { ChatEvent, ChatHandler, ChatTest } from 'effect/chat';
import { TestClock } from 'effect/testing';

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(ChatTest.layer(), { buildPerTest: true })('Ingress', (it) => {
    it.effect(
        'hands the event to its handler and annotates the current span with platform and event',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const message = yield* fake.userPosts(thread, { text: 'request' });
            const delivered = yield* Ref.make<readonly string[]>([]);
            const span = yield* Ingress.make((event) => Ref.update(delivered, Array.append(event.thread.id)))(message).pipe(Effect.andThen(Effect.currentSpan), Effect.withSpan('receive'));
            assert.deepStrictEqual(yield* Ref.get(delivered), [thread.id]);
            assert.deepStrictEqual(Object.fromEntries(span.attributes), { 'messaging.system.name': 'chat', 'messaging.operation.name': 'process', 'chat.platform': 'test', 'chat.event': message._tag });
        }),
    );

    it.effect(
        'stays interrupted when its handler is interrupted',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const message = yield* fake.userPosts(yield* fake.makeThread(), { text: 'request' });
            const interrupted = yield* Effect.exit(Ingress.make(() => Effect.interrupt)(message));
            assert.isTrue(Exit.isFailure(interrupted) && Cause.hasInterruptsOnly(interrupted.cause));
        }),
    );

    it.effect.each([
        { label: 'typed failure', run: () => Effect.fail('handler-rejected') },
        { label: 'defect', run: () => Effect.die(new RangeError('handler crashed')) },
    ])(
        'converts a $label into NotAccepted and logs the event dedupe key as refusal subject',
        Effect.fnUntraced(function* ({ run }) {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const message = yield* fake.userPosts(thread, { text: 'request' });
            const subjects = MutableRef.make(Chunk.empty<unknown>());
            const capture = Logger.make(({ fiber }) => {
                MutableRef.update(subjects, Chunk.append(fiber.getRef(References.CurrentLogAnnotations)['chat.refusal.subject']));
            });
            const refusal = yield* Ingress.make(run)(message).pipe(Effect.provide(Logger.layer([capture])), Effect.flip);
            assert.strictEqual(refusal._tag, 'NotAccepted');
            assert.deepStrictEqual(subjects.pipe(MutableRef.get, Chunk.toReadonlyArray), [ChatEvent.dedupeKey(message)]);
        }),
    );

    it.effect(
        'answers NotAccepted through ChatHandler after its handler fails',
        Effect.fnUntraced(function* () {
            const fake = yield* ChatTest.ChatTest;
            const thread = yield* fake.makeThread();
            const message = yield* fake.userPosts(thread, { text: 'request' });
            const seen = yield* Ref.make<readonly string[]>([]);
            const ingress = Ingress.layer((event) => Ref.update(seen, Array.append(event.thread.id)).pipe(Effect.andThen(Effect.fail('handler-rejected'))));
            const refusal = yield* ChatHandler.ChatHandler.use((handler) => handler.handle(message)).pipe(Effect.provide(ingress), Effect.flip);
            assert.strictEqual(refusal._tag, 'NotAccepted');
            assert.deepStrictEqual(yield* Ref.get(seen), [thread.id]);
        }),
    );

    it.effect(
        'records ingress processing duration and count with event and platform attributes',
        Effect.fnUntraced(
            function* () {
                const fake = yield* ChatTest.ChatTest;
                const thread = yield* fake.makeThread();
                const message = yield* fake.userPosts(thread, { text: 'request' });
                const execute = yield* Ingress.make(() => Effect.sleep('250 millis'))(message).pipe(Effect.forkChild);
                yield* TestClock.adjust('250 millis');
                yield* Fiber.join(execute);
                const attributes = { 'messaging.system.name': 'chat', 'messaging.operation.name': 'process', 'chat.platform': 'test', 'chat.event': message._tag };
                const [duration, count] = yield* Effect.all([Ingress.metrics.duration.pipe(Metric.withAttributes(attributes), Metric.value), Ingress.metrics.count.pipe(Metric.withAttributes(attributes), Metric.value)]);
                assert.deepStrictEqual([duration.count, duration.sum, count.count], [1, 0.25, 1]);
            },
            Effect.provideService(Metric.MetricRegistry, new Map()),
        ),
    );

    it.effect(
        'caps chat.platform attributes to _OTHER once maxPlatforms is reached',
        Effect.fnUntraced(
            function* () {
                const fake = yield* ChatTest.ChatTest;
                const thread = yield* fake.makeThread();
                const first = yield* fake.userPosts(thread, { text: 'first' });
                const second = { ...first, thread: { ...first.thread, platform: 'other-platform' } };
                const handle = Ingress.make(() => Effect.void, { maxPlatforms: 1 });
                yield* handle(first);
                yield* handle(second);
                const [kept, overflow] = yield* Effect.all([
                    Ingress.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'chat', 'messaging.operation.name': 'process', 'chat.platform': 'test', 'chat.event': first._tag }), Metric.value),
                    Ingress.metrics.count.pipe(Metric.withAttributes({ 'messaging.system.name': 'chat', 'messaging.operation.name': 'process', 'chat.platform': '_OTHER', 'chat.event': first._tag }), Metric.value),
                ]);
                assert.deepStrictEqual([kept.count, overflow.count], [1, 1]);
            },
            Effect.provideService(Metric.MetricRegistry, new Map()),
        ),
    );
});
