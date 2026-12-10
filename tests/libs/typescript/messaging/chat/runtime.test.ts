import { assert, it } from '@effect/vitest';
import { ChatDispatchError } from '@rasm/chat/errors';
import { FollowUp } from '@rasm/chat/follow-up';
import { Ingress } from '@rasm/chat/ingress';
import { TenantRouter } from '@rasm/chat/tenant-router';
import { ThreadRunner } from '@rasm/chat/thread-runner';
import { Array, Cause, Context, Deferred, Duration, Effect, ErrorReporter, Exit, Fiber, Layer, Metric, Option, Ref, Schema } from 'effect';
import { Chat, ChatError, ChatInteraction, ChatTest, ChatThread } from 'effect/chat';
import { TestClock } from 'effect/testing';

// --- [SERVICES] ------------------------------------------------------------------------

class Tenant extends Context.Service<Tenant, string>()('@rasm/test-chat/runtime.test/Tenant') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const command = ChatInteraction.command('review', { description: 'Review a document' });
const commands = ChatInteraction.group(command).toLayer({ review: (event) => Effect.succeed(ChatInteraction.defer(event, { visibility: 'public' })) });
const deferredLayer = Layer.merge(ChatTest.layer({ limits: { followUpAge: Duration.seconds(5) } }), commands.pipe(Layer.provideMerge(ChatInteraction.layer())));

const key = (platform: string, tenantId: string) => new TenantRouter.Key({ platform, tenantId });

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

it.effect.each([{ age: '5 seconds' }, { age: '7 seconds' }] as const)(
    'refuses a follow-up at $age before any adapter write',
    Effect.fnUntraced(function* ({ age }) {
        const fake = yield* ChatTest.ChatTest;
        const tracked = yield* FollowUp.track(yield* defer);
        yield* TestClock.adjust(age);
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

it.effect(
    'derives a tenant from a thread, then isolates routing by tenant and platform',
    Effect.fnUntraced(function* () {
        const slack = ChatThread.make('slack', 'workspace/channel');
        const source = TenantRouter.Key.fromThread(slack, () => Option.some('workspace'));
        assert.deepStrictEqual(source, Option.some(new TenantRouter.Key({ platform: 'slack', tenantId: 'workspace' })));
        assert.deepStrictEqual(
            TenantRouter.Key.fromThread(slack, () => Option.none()),
            Option.none(),
        );
        assert.deepStrictEqual(
            TenantRouter.Key.fromThread(slack, () => Option.some('')),
            Option.none(),
        );
        const router = yield* TenantRouter.make(({ platform, tenantId }) => Effect.succeed(tenantId === 'unknown' ? Option.none() : Option.some(Layer.succeed(Tenant, `${platform}/${tenantId}`))));
        assert.strictEqual(yield* Tenant.use(Effect.succeed).pipe(Effect.provide(router.get(key('slack', 'one')))), 'slack/one');
        assert.strictEqual(yield* Tenant.use(Effect.succeed).pipe(Effect.provide(router.get(key('slack', 'two')))), 'slack/two');
        assert.strictEqual(yield* Tenant.use(Effect.succeed).pipe(Effect.provide(router.get(key('discord', 'one')))), 'discord/one');
        const error = yield* Effect.flip(Tenant.use(Effect.succeed).pipe(Effect.provide(router.get(key('slack', 'unknown')))));
        assert.deepStrictEqual(error.reason, { _tag: 'UnknownTenant', platform: 'slack', tenantId: 'unknown' });
    }),
);

it.effect(
    'serializes work for one logical thread while admitting another thread concurrently',
    Effect.fnUntraced(function* () {
        const runner = yield* ThreadRunner;
        const entered = yield* Deferred.make<void>();
        const release = yield* Deferred.make<void>();
        const trace = yield* Ref.make<readonly string[]>([]);
        const thread = ChatThread.make('test', 'one');
        const first = yield* runner.run(thread, () => Ref.update(trace, Array.append('first')).pipe(Effect.andThen(Deferred.succeed(entered, undefined)), Effect.andThen(Deferred.await(release)), Effect.andThen(Ref.update(trace, Array.append('first finished'))))).pipe(Effect.forkChild);
        yield* Deferred.await(entered);
        assert.isTrue(yield* runner.isRunning(thread));
        const second = yield* runner.run(ChatThread.make('test', 'one'), () => Ref.update(trace, Array.append('second'))).pipe(Effect.forkChild({ startImmediately: true }));
        yield* runner.run(ChatThread.make('test', 'two'), () => Ref.update(trace, Array.append('other')));
        assert.deepStrictEqual(yield* Ref.get(trace), ['first', 'other']);
        yield* Deferred.succeed(release, undefined);
        yield* Fiber.join(first);
        yield* Fiber.join(second);
        assert.deepStrictEqual(yield* Ref.get(trace), ['first', 'other', 'first finished', 'second']);
        assert.isFalse(yield* runner.isRunning(thread));
    }, Effect.provide(ThreadRunner.layer)),
);

it.effect(
    'cancelPrevious releases the preceding turn via its stop signal before starting the next',
    Effect.fnUntraced(function* () {
        const runner = yield* ThreadRunner;
        const thread = ChatThread.make('test', 'turn');
        const entered = yield* Deferred.make<void>();
        const signals = yield* Ref.make<readonly boolean[]>([]);
        const previous = yield* runner
            .run(thread, ({ isStopped, stopSignal }) =>
                Effect.gen(function* () {
                    yield* Ref.update(signals, Array.append(yield* isStopped));
                    yield* Deferred.succeed(entered, undefined);
                    yield* stopSignal;
                    yield* Ref.update(signals, Array.append(yield* isStopped));
                }),
            )
            .pipe(Effect.forkChild);
        yield* Deferred.await(entered);
        yield* runner.run(thread, ({ isStopped }) => Effect.flatMap(isStopped, (stopped) => Ref.update(signals, Array.append(stopped))), { cancelPrevious: true });
        yield* Fiber.join(previous);
        assert.deepStrictEqual(yield* Ref.get(signals), [false, true, false]);
        assert.isFalse(yield* runner.stop(thread));
    }, Effect.provide(ThreadRunner.layer)),
);

it.effect(
    'cleans running state on work failure and accepts a new turn',
    Effect.fnUntraced(function* () {
        const runner = yield* ThreadRunner;
        const thread = ChatThread.make('test', 'turn');
        assert.strictEqual(yield* Effect.flip(runner.run(thread, () => Effect.fail('refused'))), 'refused');
        assert.isFalse(yield* runner.isRunning(thread));
        assert.strictEqual(yield* runner.run(thread, () => Effect.succeed('next')), 'next');
    }, Effect.provide(ThreadRunner.layer)),
);

it('reports window expiry as an expected informational outcome rather than a warning', () => {
    const error = ChatDispatchError.of({ _tag: 'WindowExpired', thread: ChatThread.make('whatsapp', 'conversation') }, 'chat');
    const unknown = ChatDispatchError.of({ _tag: 'UnknownTenant', platform: 'slack', tenantId: 'workspace' }, 'chat');
    assert.deepStrictEqual([error[ErrorReporter.severity], error[ErrorReporter.ignore]], ['Info', true]);
    assert.deepStrictEqual([unknown[ErrorReporter.severity], unknown[ErrorReporter.ignore]], ['Warn', false]);
});
