import { assert, it } from '@effect/vitest';
import { Ingress } from '@rasm/chat/ingress';
import { Array, Cause, Effect, Exit, Fiber, Metric, Ref } from 'effect';
import { ChatTest } from 'effect/chat';
import { TestClock } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

it.effect(
    'routes an accepted ingress event and turns handler failures into NotAccepted without swallowing interruption',
    Effect.fnUntraced(function* () {
        const fake = yield* ChatTest.ChatTest;
        const thread = yield* fake.makeThread();
        const message = yield* fake.userPosts(thread, { text: 'request' });
        const delivered = yield* Ref.make<readonly string[]>([]);
        yield* Ingress.make((event) => Ref.update(delivered, Array.append(event.thread.id)))(message);
        assert.deepStrictEqual(yield* Ref.get(delivered), [thread.id]);
        const refusal = yield* Effect.flip(Ingress.make(() => Effect.fail('handler-rejected'))(message));
        assert.strictEqual(refusal._tag, 'NotAccepted');
        const interrupted = yield* Effect.exit(Ingress.make(() => Effect.interrupt)(message));
        assert.isTrue(Exit.isFailure(interrupted) && Cause.hasInterruptsOnly(interrupted.cause));
    }, Effect.provide(ChatTest.layer())),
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
        Effect.provide(ChatTest.layer()),
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);
