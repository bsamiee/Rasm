import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionEvents } from '@rasm/web-extension/events';
import { Scripting } from '@rasm/web-extension/scripting';
import { Storage } from '@rasm/web-extension/storage';
import { Array, Context, Deferred, Effect, Exit, Fiber, Logger, Match, MutableRef, Option, Predicate, Record, Ref, Schema, Scope, Stream } from 'effect';
import { expect, it, onTestFinished, vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const VisitsSchema = Schema.Record(Schema.String, Schema.Finite);
const PositiveId = Schema.Int.check(Schema.isGreaterThan(0));
const ColorsSchema = Schema.Struct({
    seed: Schema.NonEmptyString,
    accent: Schema.NonEmptyString,
});
const IncomingFrame = Schema.TaggedUnion({
    Ping: { id: Schema.Int },
    Done: {},
});
const BinaryOutgoing = Schema.TaggedUnion({
    Thumb: { url: Schema.String, blob: Schema.instanceOf(Blob) },
});
const EncodedOutgoing = Schema.Struct({ count: Schema.FiniteFromString });
const CheckedOutgoing = Schema.Struct({ count: Schema.Int });

class Prefix extends Context.Service<Prefix, string>()('@rasm/test-web-extension/storage-events-port.test/Prefix') {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeEvent = <Args extends readonly unknown[], Extra extends readonly unknown[] = readonly []>() => {
    const listeners = new Map<(...args: Args) => void, Extra>();
    const addCalls = MutableRef.make<readonly Extra[]>([]);
    return {
        event: {
            addListener: (callback: (...args: Args) => void, ...extra: Extra): void => {
                listeners.set(callback, extra);
                MutableRef.update(addCalls, Array.append(extra));
            },
            removeListener: (callback: (...args: Args) => void): void => {
                listeners.delete(callback);
            },
        },
        emit: (...args: Args): void => {
            [...listeners.keys()].forEach((listener) => listener(...args));
        },
        size: () => listeners.size,
        filters: () => MutableRef.get(addCalls),
    };
};

const makeStorageArea = (failWith?: Error) => {
    const store = new Map<string, unknown>();
    const run = <A>(work: () => A): Promise<A> => (failWith === undefined ? Promise.resolve(work()) : Promise.reject(failWith));
    return {
        store,
        area: {
            get: (keys?: string | Record.ReadonlyRecord<string, unknown> | null) =>
                run(() =>
                    Match.value(keys).pipe(
                        Match.when(Predicate.isString, (key) => (store.has(key) ? { [key]: store.get(key) } : {})),
                        Match.when(Predicate.isNullish, () => Record.fromEntries(store.entries())),
                        Match.orElse((defaults) => Record.fromEntries(Record.toEntries(defaults).map(([key, fallback]) => [key, store.has(key) ? store.get(key) : fallback] as const))),
                    ),
                ),
            set: (items: Record.ReadonlyRecord<string, unknown>) =>
                run(() => {
                    Record.toEntries(items).forEach(([key, value]) => {
                        store.set(key, value);
                    });
                }),
            remove: (keys: string | readonly string[]) =>
                run(() => {
                    (Predicate.isString(keys) ? [keys] : keys).forEach((key) => {
                        store.delete(key);
                    });
                }),
            clear: () =>
                run(() => {
                    store.clear();
                }),
        },
    };
};

const stubStorage = (failWith?: Error) => {
    const sync = makeStorageArea(failWith);
    const local = makeStorageArea(failWith);
    const session = makeStorageArea(failWith);
    vi.stubGlobal('browser', { storage: { sync: sync.area, local: local.area, session: session.area } });
    onTestFinished(() => {
        vi.unstubAllGlobals();
    });
    return { sync, local, session };
};

const makePort = (name: string) => {
    const onMessage = makeEvent<[message: unknown]>();
    const onDisconnect = makeEvent<[]>();
    const posted = MutableRef.make<readonly unknown[]>([]);
    const disconnected = MutableRef.make(false);
    const port: Parameters<typeof Scripting.port>[0] = {
        name,
        onMessage: onMessage.event,
        onDisconnect: onDisconnect.event,
        postMessage: (message: unknown): void => {
            if (MutableRef.get(disconnected)) {
                throw new Error('Attempting to use a disconnected port object');
            }
            MutableRef.update(posted, Array.append(message));
        },
        disconnect: (): void => {
            MutableRef.set(disconnected, true);
        },
    };
    return {
        port,
        deliver: (message: unknown) => onMessage.emit(message),
        closeRemote: () => {
            MutableRef.set(disconnected, true);
            onDisconnect.emit();
        },
        posted: () => MutableRef.get(posted),
        listenerCounts: () => ({ message: onMessage.size(), disconnect: onDisconnect.size() }),
        isDisconnected: () => MutableRef.get(disconnected),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it('reads, validates, writes, removes, and clears structured values across storage areas', async () => {
    stubStorage();
    const result = await Effect.gen(function* () {
        const missing = yield* Storage.get('session', 'visits', VisitsSchema);
        yield* Storage.set('session', { visits: { '1': 100, '2': 200 }, corrupt: 'not-a-record', extra: true });
        const present = yield* Storage.get('session', 'visits', VisitsSchema);
        const corrupt = yield* Storage.get('session', 'corrupt', VisitsSchema);
        yield* Storage.remove('session', 'corrupt');
        yield* Storage.remove('session', ['visits', 'extra'] as const);
        const removed = yield* Storage.get('session', 'visits', VisitsSchema);

        yield* Storage.set('local', { keep: 'yes', drop: 'no' });
        yield* Storage.clear('local');
        const cleared = yield* Storage.get('local', 'keep', Schema.String);

        const defaults = { seed: '#9580FF', accent: '#9580FF' };
        const initial = yield* Storage.getMany('sync', defaults, ColorsSchema);
        yield* Storage.set('sync', { seed: '#112233' });
        const merged = yield* Storage.getMany('sync', defaults, ColorsSchema);
        yield* Storage.set('sync', { seed: '' });
        const recovered = yield* Storage.getMany('sync', defaults, ColorsSchema);

        return { missing, present, corrupt, removed, cleared, initial, merged, recovered };
    }).pipe(Effect.runPromise);

    expect(result).toStrictEqual({
        missing: Option.none(),
        present: Option.some({ '1': 100, '2': 200 }),
        corrupt: Option.none(),
        removed: Option.none(),
        cleared: Option.none(),
        initial: { seed: '#9580FF', accent: '#9580FF' },
        merged: { seed: '#112233', accent: '#9580FF' },
        recovered: { seed: '#9580FF', accent: '#9580FF' },
    });
});

it('maps rejected storage calls into ExtensionError with Unreadable and Refused reasons', async () => {
    stubStorage(new Error('quota exceeded'));
    const reasons = await Effect.all({
        get: Effect.flip(Storage.get('local', 'k', Schema.String)),
        getMany: Effect.flip(Storage.getMany('sync', { seed: '#000' }, Schema.Struct({ seed: Schema.String }))),
        set: Effect.flip(Storage.set('sync', { seed: '#000' })),
        remove: Effect.flip(Storage.remove('local', 'k')),
        clear: Effect.flip(Storage.clear('session')),
    }).pipe(Effect.runPromise);

    expect({
        get: reasons.get.reason._tag,
        getMany: reasons.getMany.reason._tag,
        set: reasons.set.reason._tag,
        remove: reasons.remove.reason._tag,
        clear: reasons.clear.reason._tag,
    }).toStrictEqual({
        get: 'Unreadable',
        getMany: 'Unreadable',
        set: 'Refused',
        remove: 'Refused',
        clear: 'Refused',
    });
});

it('streams Chrome events with optional filters and detaches on stream end', async () => {
    const tabs = makeEvent<[tabId: number, url: string]>();
    const windows = makeEvent<[windowId: number], [filter?: { readonly windowTypes: readonly string[] }]>();

    const result = await Effect.gen(function* () {
        const tabFiber = yield* ExtensionEvents.stream(tabs.event).pipe(Stream.take(2), Stream.runCollect, Effect.forkScoped);
        const winFiber = yield* ExtensionEvents.stream(windows.event, { extra: [{ windowTypes: ['normal'] }] }).pipe(Stream.take(1), Stream.runCollect, Effect.forkScoped);
        yield* Effect.yieldNow;
        const activeCounts = { tabs: tabs.size(), windows: windows.size() };
        tabs.emit(1, 'https://a.test');
        tabs.emit(2, 'https://b.test');
        windows.emit(7);
        const receivedTabs = yield* Fiber.join(tabFiber);
        const receivedWindows = yield* Fiber.join(winFiber);
        return { activeCounts, detachedCounts: { tabs: tabs.size(), windows: windows.size() }, receivedTabs, receivedWindows, filters: windows.filters() };
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(result).toStrictEqual({
        activeCounts: { tabs: 1, windows: 1 },
        detachedCounts: { tabs: 0, windows: 0 },
        receivedTabs: [
            [1, 'https://a.test'],
            [2, 'https://b.test'],
        ],
        receivedWindows: [[7]],
        filters: [[{ windowTypes: ['normal'] }]],
    });
});

it('registers scoped sync and Effect handlers, isolates handler failures, and interrupts in-flight fibers on close', async () => {
    const clicks = makeEvent<[id: number]>();
    const hangs = makeEvent<[]>();
    const syncSource = makeEvent<[value: string], [filter?: { readonly tag: string }]>();
    const syncSeen = MutableRef.make<readonly string[]>([]);

    const result = await Effect.gen(function* () {
        const handled = yield* Ref.make<readonly string[]>([]);
        const started = yield* Deferred.make<void>();
        const interrupted = yield* Deferred.make<boolean>();
        const scope = yield* Scope.make();

        yield* ExtensionEvents.listen(
            syncSource.event,
            (value) => {
                MutableRef.update(syncSeen, Array.append(value));
            },
            { tag: 'main' },
        ).pipe(Effect.provideService(Scope.Scope, scope));
        yield* ExtensionEvents.handle(clicks.event, (id) =>
            Effect.gen(function* () {
                const prefix = yield* Prefix;
                const valid = yield* Schema.decodeEffect(PositiveId)(id);
                yield* Ref.update(handled, Array.append(`${prefix}:${valid}`));
            }),
        ).pipe(Effect.provideService(Prefix, 'tab'), Effect.provideService(Scope.Scope, scope), Effect.provide(Logger.layer([])));
        yield* ExtensionEvents.handle(hangs.event, () =>
            Deferred.succeed(started, undefined).pipe(
                Effect.andThen(Effect.never),
                Effect.onInterrupt(() => Deferred.succeed(interrupted, true)),
            ),
        ).pipe(Effect.provideService(Scope.Scope, scope), Effect.provide(Logger.layer([])));

        syncSource.emit('hello');
        clicks.emit(0);
        clicks.emit(1);
        hangs.emit();
        yield* Deferred.await(started);
        clicks.emit(2);
        yield* Effect.yieldNow;
        yield* Scope.close(scope, Exit.void);

        return {
            syncSeen: MutableRef.get(syncSeen),
            syncFilters: syncSource.filters(),
            handled: yield* Ref.get(handled),
            interrupted: yield* Deferred.await(interrupted),
            detached: { clicks: clicks.size(), hangs: hangs.size(), sync: syncSource.size() },
        };
    }).pipe(Effect.runPromise);

    expect(result).toStrictEqual({
        syncSeen: ['hello'],
        syncFilters: [[{ tag: 'main' }]],
        handled: ['tab:1', 'tab:2'],
        interrupted: true,
        detached: { clicks: 0, hangs: 0, sync: 0 },
    });
});

it('resolves ExtensionEvents.once on first emission and cleans up on interruption', async () => {
    const source = makeEvent<[code: string]>();
    const pending = makeEvent<[code: string]>();

    const result = await Effect.gen(function* () {
        const waiting = yield* Effect.forkChild(ExtensionEvents.once(source.event));
        const cancelling = yield* Effect.forkChild(ExtensionEvents.once(pending.event));
        yield* Effect.yieldNow;
        const before = { source: source.size(), pending: pending.size() };
        source.emit('ready');
        yield* Fiber.interrupt(cancelling);
        const value = yield* Fiber.join(waiting);
        return { before, value, after: { source: source.size(), pending: pending.size() } };
    }).pipe(Effect.runPromise);

    expect(result).toStrictEqual({
        before: { source: 1, pending: 1 },
        value: ['ready'],
        after: { source: 0, pending: 0 },
    });
});

it('survives malformed incoming frames on Scripting.port with and without onDecodeError', async () => {
    const withHook = makePort('host');
    const withoutHook = makePort('silent');
    const rejected = MutableRef.make<readonly { readonly payload: unknown; readonly hasMessage: boolean }[]>([]);

    const result = await Effect.gen(function* () {
        const hooked = yield* Scripting.port(withHook.port, IncomingFrame, {
            onDecodeError: (payload, cause) => {
                MutableRef.update(rejected, Array.append({ payload, hasMessage: cause.message.length > 0 }));
            },
        });
        const silent = yield* Scripting.port(withoutHook.port, IncomingFrame);
        const collectHooked = yield* Stream.runCollect(hooked.messages).pipe(Effect.forkScoped);
        const collectSilent = yield* Stream.runCollect(silent.messages).pipe(Effect.forkScoped);

        withHook.deliver({ _tag: 'Ping', id: 1 });
        withHook.deliver({ _tag: 'Ping', id: 'bad' });
        withHook.deliver(null);
        withHook.deliver({ _tag: 'Ping', id: 2 });
        withHook.closeRemote();

        withoutHook.deliver({ bogus: true });
        withoutHook.deliver({ _tag: 'Done' });
        withoutHook.closeRemote();

        return {
            hooked: yield* Fiber.join(collectHooked),
            silent: yield* Fiber.join(collectSilent),
        };
    }).pipe(Effect.scoped, Effect.provide(Logger.layer([])), Effect.runPromise);

    expect(result).toStrictEqual({
        hooked: [
            { _tag: 'Ping', id: 1 },
            { _tag: 'Ping', id: 2 },
        ],
        silent: [{ _tag: 'Done' }],
    });
    expect(MutableRef.get(rejected)).toStrictEqual([
        { payload: { _tag: 'Ping', id: 'bad' }, hasMessage: true },
        { payload: null, hasMessage: true },
    ]);
    expect(withHook.isDisconnected()).toBe(true);
    expect(withHook.listenerCounts()).toStrictEqual({ message: 0, disconnect: 0 });
});

it('encodes and validates outgoing payloads when outgoing schema is supplied, preserves binary instances, and passes through when omitted', async () => {
    const binary = makePort('binary');
    const encoded = makePort('encoded');
    const checked = makePort('checked');
    const raw = makePort('raw');
    const blob = new Blob(['pixel-data'], { type: 'image/webp' });
    const thumb = BinaryOutgoing.cases.Thumb.make({ url: 'https://example.test', blob });

    const result = await Effect.gen(function* () {
        const binaryChannel = yield* Scripting.port(binary.port, IncomingFrame, { outgoing: BinaryOutgoing });
        const encodedChannel = yield* Scripting.port(encoded.port, IncomingFrame, { outgoing: EncodedOutgoing });
        const checkedChannel = yield* Scripting.port(checked.port, IncomingFrame, { outgoing: CheckedOutgoing });
        const rawChannel = yield* Scripting.port(raw.port, IncomingFrame);

        yield* binaryChannel.send(thumb);
        yield* encodedChannel.send({ count: 42 });
        yield* checkedChannel.send({ count: 7 });
        const invalidOutgoing = yield* Effect.flip(checkedChannel.send({ count: 1.5 }));
        const ping = IncomingFrame.cases.Ping.make({ id: 9 });
        yield* rawChannel.send(ping);
        binary.closeRemote();
        const disconnectedSend = yield* Effect.flip(binaryChannel.send(thumb));
        const [postedBinary] = binary.posted();
        const decodedBinary = yield* Schema.decodeUnknownEffect(BinaryOutgoing)(postedBinary);

        return {
            sameBlob: decodedBinary.blob === blob,
            sameRawReference: raw.posted()[0] === ping,
            encodedPosted: encoded.posted(),
            checkedPosted: checked.posted(),
            invalidIsSchemaError: Schema.isSchemaError(invalidOutgoing),
            disconnectedReason: Option.liftPredicate(disconnectedSend, Schema.is(ExtensionError)).pipe(Option.map(({ reason }) => reason._tag)),
        };
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(result).toStrictEqual({
        sameBlob: true,
        sameRawReference: true,
        encodedPosted: [{ count: '42' }],
        checkedPosted: [{ count: 7 }],
        invalidIsSchemaError: true,
        disconnectedReason: Option.some('Unavailable'),
    });
});

it('delivers bursts exceeding 64 synchronous frames over Scripting.port with zero dropped messages', async () => {
    const burst = makePort('burst');
    const count = 200;
    const expected = Array.makeBy(count, (id) => ({ _tag: 'Ping' as const, id }));

    const received = await Effect.gen(function* () {
        const channel = yield* Scripting.port(burst.port, IncomingFrame);
        expected.forEach((frame) => burst.deliver(frame));
        burst.closeRemote();
        return yield* Stream.runCollect(channel.messages);
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(received).toStrictEqual(expected);
});

it('survives unrelated or malformed storage changes on Storage.changes without terminating the stream', async () => {
    const onChanged = makeEvent<[changes: Record.ReadonlyRecord<string, chrome.storage.StorageChange>]>();
    const rejected = MutableRef.make<readonly unknown[]>([]);
    vi.stubGlobal('browser', { storage: { sync: { onChanged: onChanged.event } } });
    onTestFinished(() => {
        vi.unstubAllGlobals();
    });

    const TargetChange = Schema.Struct({ seed: Schema.Struct({ newValue: Schema.NonEmptyString }) });
    const received = await Effect.gen(function* () {
        const fiber = yield* Storage.changes('sync', TargetChange, {
            onDecodeError: (changes) => {
                MutableRef.update(rejected, Array.append(changes));
            },
        }).pipe(Stream.take(2), Stream.runCollect, Effect.forkScoped);
        yield* Effect.yieldNow;
        onChanged.emit({ unrelated: { newValue: 123 } });
        onChanged.emit({ seed: { newValue: '#112233' } });
        onChanged.emit({ seed: { newValue: '' } });
        onChanged.emit({ seed: { newValue: '#445566' } });
        return yield* Fiber.join(fiber);
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(received).toStrictEqual([{ seed: { newValue: '#112233' } }, { seed: { newValue: '#445566' } }]);
    expect(MutableRef.get(rejected)).toStrictEqual([{ unrelated: { newValue: 123 } }, { seed: { newValue: '' } }]);
    expect(onChanged.size()).toBe(0);
});

it('forwards bufferSize and strategy options on ExtensionEvents.stream and captures sync failures via ExtensionError.try', async () => {
    const source = makeEvent<[value: number]>();
    const result = await Effect.gen(function* () {
        const fiber = yield* ExtensionEvents.stream(source.event, { bufferSize: 2, strategy: 'dropping' }).pipe(Stream.take(2), Stream.runCollect, Effect.forkScoped);
        yield* Effect.yieldNow;
        [1, 2, 3, 4].forEach((value) => source.emit(value));
        const dropped = yield* Fiber.join(fiber);
        const ok = yield* ExtensionError.try('parse', () => 42);
        const failed = yield* Effect.flip(
            ExtensionError.try(
                'port',
                () => {
                    throw new Error('closed');
                },
                { _tag: 'Unavailable' },
            ),
        );
        return { dropped, ok, reason: failed.reason._tag };
    }).pipe(Effect.scoped, Effect.runPromise);

    expect(result).toStrictEqual({ dropped: [[1], [2]], ok: 42, reason: 'Unavailable' });
});
