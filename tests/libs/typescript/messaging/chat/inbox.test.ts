import { assert, layer } from '@effect/vitest';
import { Inbox } from '@rasm/chat/inbox';
import { Array, Deferred, Effect, Fiber, Formatter, Layer, Logger, Metric, Number, Ref } from 'effect';
import { ChatEvent, ChatTest } from 'effect/chat';
import { PersistedQueue } from 'effect/persistence';
import { Assert, TestClock, TestConsole } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const queue = PersistedQueue.layer.pipe(Layer.provide(PersistedQueue.layerStoreMemory));

const receive = Effect.fnUntraced(function* (text: string) {
    const fake = yield* ChatTest.ChatTest;
    return { fake, event: yield* fake.userPosts(yield* fake.makeThread(), { text }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(ChatTest.layer(), { buildPerTest: true })('Inbox', (methods) => {
    methods.effect.each([
        { label: 'typed failure', run: Effect.fail('handler-rejected'), logged: 'handler-rejected' },
        { label: 'defect', run: Effect.die(new RangeError('handler crashed')), logged: 'handler crashed' },
    ])(
        'refuses an event whose handler ends in a $label, logging its cause and key',
        Effect.fnUntraced(function* ({ run, logged }) {
            const { fake, event } = yield* receive('request');
            const refusal = yield* fake.deliver(event).pipe(Effect.provide([Inbox.layer(() => run), Logger.layer([Logger.consoleLogFmt])]), Effect.flip);
            const lines = Formatter.format(yield* TestConsole.logLines);
            assert.strictEqual(refusal._tag, 'NotAccepted');
            assert.include(lines, logged);
            assert.include(lines, ChatEvent.dedupeKey(event));
        }),
    );

    methods.effect(
        'stays interrupted when its handler is interrupted',
        Effect.fnUntraced(function* () {
            const { fake, event } = yield* receive('request');
            Assert.hasInterruptsOnly(yield* fake.deliver(event).pipe(Effect.provide(Inbox.layer(() => Effect.interrupt)), Effect.exit));
        }),
    );

    methods.effect(
        'records how long an event took and names its span, by platform and kind',
        Effect.fnUntraced(
            function* () {
                const { fake, event } = yield* receive('request');
                const spanAttributes = yield* Ref.make<object>({});
                const handle = () =>
                    Effect.currentSpan.pipe(
                        Effect.flatMap(({ attributes }) => Ref.set(spanAttributes, Object.fromEntries(attributes))),
                        Effect.andThen(Effect.sleep('250 millis')),
                    );
                const delivery = yield* fake.deliver(event).pipe(Effect.provide(Inbox.layer(handle)), Effect.forkChild);
                yield* TestClock.adjust('250 millis');
                yield* Fiber.join(delivery);
                const attributes = { 'chat.platform': 'test', 'chat.event': 'MessageCreated' };
                assert.containSubset(yield* Ref.get(spanAttributes), { ...attributes, 'messaging.operation.name': 'process' });
                assert.containSubset(yield* Metric.snapshot, [
                    { id: 'messaging.process.duration', attributes, state: { count: 1, sum: 0.25 } },
                    { id: 'messaging.client.consumed.messages', attributes, state: { count: 1 } },
                ]);
            },
            Effect.provideService(Metric.MetricRegistry, new Map()),
        ),
    );

    methods.effect(
        'accepts an event before a slow handler ends, runs it once however often it is delivered, and lets a stop pass it',
        Effect.fnUntraced(function* () {
            const { fake, event } = yield* receive('long question');
            const [stopSignal, eventTags] = yield* Effect.all([Deferred.make<void>(), Ref.make(Array.empty<string>())]);
            const inbox = Inbox.layerQueued((queuedEvent) => (queuedEvent._tag === 'StopRequested' ? Deferred.succeed(stopSignal, undefined) : Deferred.await(stopSignal)).pipe(Effect.andThen(Ref.update(eventTags, Array.append(queuedEvent._tag)))), { concurrency: 1 });
            yield* Effect.gen(function* () {
                yield* Effect.replicateEffect(fake.deliver(event), 2, { discard: true });
                assert.deepStrictEqual(yield* Ref.get(eventTags), []);
                yield* fake.deliver({ _tag: 'StopRequested', thread: event.thread, id: 'stop-1', userId: 'user', messageIds: [], raw: {} });
                yield* TestClock.adjust('1 minute');
            }).pipe(Effect.provide(Layer.provide(inbox, queue)));
            assert.sameMembers([...(yield* Ref.get(eventTags))], ['StopRequested', 'MessageCreated']);
        }),
    );

    methods.effect(
        'works its queue again once the store of the queue answers',
        Effect.fnUntraced(function* () {
            const { fake, event } = yield* receive('request');
            const [handleCount, outages] = yield* Effect.all([Ref.make(0), Ref.make(3)]);
            const offline = Effect.fail(new PersistedQueue.PersistedQueueError({ message: 'store offline' }));
            const failing = Layer.effect(
                PersistedQueue.PersistedQueueStore,
                Effect.map(PersistedQueue.PersistedQueueStore, (store) => ({ ...store, take: (options) => Effect.flatMap(Ref.getAndUpdate(outages, Number.decrement), (left) => (left > 0 ? offline : store.take(options))) })),
            ).pipe(Layer.provide(PersistedQueue.layerStoreMemory));
            const inbox = Inbox.layerQueued(() => Ref.update(handleCount, Number.increment), { concurrency: 1 }).pipe(Layer.provide(PersistedQueue.layer), Layer.provide(failing));
            yield* Effect.andThen(fake.deliver(event), TestClock.adjust('1 minute')).pipe(Effect.provide([inbox, Logger.layer([Logger.consoleLogFmt])]));
            const lines = (yield* TestConsole.logLines).filter((line) => Formatter.format(line).includes('store offline'));
            assert.deepStrictEqual([yield* Ref.get(handleCount), lines.length], [1, 3]);
        }),
    );

    methods.effect(
        'handles a queued event again after its handler failed',
        Effect.fnUntraced(function* () {
            const { fake, event } = yield* receive('request');
            const attempts = yield* Ref.make(0);
            const inbox = Inbox.layerQueued(() => Effect.flatMap(Ref.updateAndGet(attempts, Number.increment), (count) => (count < 3 ? Effect.fail('model unavailable') : Effect.void)));
            yield* Effect.andThen(fake.deliver(event), TestClock.adjust('1 minute')).pipe(Effect.provide([Layer.provide(inbox, queue), Logger.layer([Logger.consoleLogFmt])]));
            assert.strictEqual(yield* Ref.get(attempts), 3);
            assert.strictEqual((yield* TestConsole.logLines).filter((line) => Formatter.format(line).includes('model unavailable')).length, 2);
        }),
    );
});
