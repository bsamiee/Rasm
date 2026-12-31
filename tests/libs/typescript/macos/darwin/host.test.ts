import { assert, layer, vi } from '@effect/vitest';
import { assertDefined, assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { DarwinHost } from '@rasm/darwin/host';
import { DarwinNotifications } from '@rasm/darwin/notifications';
import { sdk } from '@rasm/darwin/sdk';
import { Duration, Effect, Layer, Option, Result, Schema, Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePointer = Schema.decodeUnknownSync(Schema.BigInt);

// --- [FIXTURES] ------------------------------------------------------------------------

const register = (name: string) => Effect.succeed({ state: Effect.succeed(name === sdk.strings.notify.kOSThermalNotificationPressureLevelName ? 2n : 0n), setState: () => Effect.void, check: Effect.succeed(false) });

const supplyPower = Effect.fnUntraced(function* (estimate: number, adapter?: Parameters<Ffi['Service']['createValue']>[0]) {
    const [{ functions, createValue }, stack] = yield* Effect.all([Ffi, Ffi.scopedStack]);
    const create = (value: NonNullable<typeof adapter>) => Effect.fromResult(createValue(value, stack));
    const [snapshot, sources, providing] = yield* Effect.all([create('snapshot'), create([{ Name: 'InternalBattery-0', 'Current Capacity': 85 }, { Name: 'Desk UPS' }]), create('AC Power')]);
    const copy = (reference: bigint) => () => (reference === 0n ? 0n : functions.CFRetain(reference));
    vi.spyOn(functions, 'IOPSCopyPowerSourcesInfo').mockImplementation(copy(snapshot));
    vi.spyOn(functions, 'IOPSCopyPowerSourcesList').mockImplementation(copy(sources));
    vi.spyOn(functions, 'IOPSGetProvidingPowerSourceType').mockReturnValue(providing);
    vi.spyOn(functions, 'IOPSGetBatteryWarningLevel').mockReturnValue(2);
    vi.spyOn(functions, 'IOPSGetTimeRemainingEstimate').mockReturnValue(estimate);
    vi.spyOn(functions, 'IOPSGetPowerSourceDescription').mockImplementation((information, source) => {
        assert.strictEqual(information, snapshot);
        return decodePointer(source);
    });
    const details = adapter === undefined ? 0n : yield* create(adapter);
    vi.spyOn(functions, 'IOPSCopyExternalPowerAdapterDetails').mockImplementation(copy(details));
});

const readPower = (...args: Parameters<typeof supplyPower>) =>
    Effect.andThen(
        supplyPower(...args),
        DarwinHost.use(({ power }) => power),
    );

const supplyPressure = Effect.gen(function* () {
    const [{ functions, createValue }, stack] = yield* Effect.all([Ffi, Ffi.scopedStack]);
    const advisory = yield* Effect.fromResult(createValue({ cpu: 1, battery: 3 }, stack));
    const memory = vi.spyOn(functions, 'sysctlbyname').mockImplementation((name, value) => {
        assertInstanceOf(value, Int32Array);
        value.set([name === 'kern.memorystatus_vm_pressure_level' ? 2 : 34]);
        return 0;
    });
    const lowPower = vi.spyOn(functions, 'darwin_low_power_mode_read').mockReturnValue(1);
    const load = vi.spyOn(functions, 'IOCopySystemLoadAdvisoryDetailed').mockImplementation(functions.CFRetain.bind(functions, advisory));
    return { functions, memory, lowPower, load };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Ffi.layer)('DarwinHost.changes', (suite) => {
    suite.effect.each([
        { observer: 37n, result: 'updates only Low Power Mode' },
        { observer: 0n, result: 'fails before sampling' },
    ])(
        '$result and releases the subscription for observer $observer',
        Effect.fnUntraced(function* ({ observer }) {
            const { functions, memory, lowPower, load } = yield* supplyPressure;
            yield* supplyPower(1800);
            lowPower.mockReturnValueOnce(0);
            const observed = vi.spyOn(functions, 'darwin_low_power_mode_observe').mockReturnValue(observer);
            const stopped = vi.spyOn(functions, 'darwin_low_power_mode_stop').mockReturnValue(undefined);
            const unsubscribe = vi.fn<() => void>(() => {
                assert.deepStrictEqual(stopped.mock.calls, observer === 0n ? [] : [[observer]]);
            });
            const relay = vi.fn<DarwinNotifications['Service']['relay']>((name, source) =>
                Effect.sync(() => {
                    const channel = observed.mock.calls[0]?.[0];
                    assert.strictEqual(name, typeof channel === 'string' ? `${channel}/memory` : assert.fail('Expected a notification channel'));
                    assert.strictEqual(source._tag, 'MemoryPressure');
                    assert.deepStrictEqual([memory.mock.calls, load.mock.calls, lowPower.mock.calls], [[], [], []]);
                }),
            );
            const signals = Layer.mock(DarwinNotifications, {
                register,
                relay,
                watch: (names) =>
                    Effect.acquireRelease(
                        Effect.sync(() => {
                            assert.deepStrictEqual(observed.mock.calls, []);
                            const [, name] = names;
                            assertDefined(name);
                            assert.includeMembers([...names], Object.values(sdk.strings.notify));
                            return Stream.fromIterable([name, name], { chunkSize: 1 });
                        }),
                        () => Effect.sync(unsubscribe),
                    ),
            });
            const updates = yield* DarwinHost.use(({ changes }) => changes.pipe(Stream.take(2), Stream.runCollect)).pipe(Effect.provide(DarwinHost.layerNoDeps.pipe(Layer.provide(signals))), Effect.result);
            assert.deepStrictEqual([observed.mock.calls.length, unsubscribe.mock.calls.length], [1, 1]);
            Result.match(updates, {
                onFailure: (error) => {
                    assert.strictEqual(observer, 0n);
                    assert.include(error.reason, { _tag: 'BadResource', method: 'changes' });
                    assert.deepStrictEqual([relay.mock.calls, lowPower.mock.calls, memory.mock.calls, load.mock.calls], [[], [], [], []]);
                },
                onSuccess: (states) => {
                    assert.strictEqual(observer, 37n);

                    assert.deepStrictEqual([relay.mock.calls.length, memory.mock.calls.length, load.mock.calls.length, lowPower.mock.calls.length], [1, 2, 1, 2]);
                    assert.deepStrictEqual(
                        states.map(({ lowPowerMode }) => lowPowerMode),
                        [false, true],
                    );
                    const [first, next] = states;
                    assertDefined(first);
                    assert.strictEqual(first.power.provider, 'kIOPMACPowerKey');

                    assert.deepStrictEqual(next, { ...first, lowPowerMode: true });
                },
            });
        }),
    );
});

layer(DarwinHost.layerNoDeps.pipe(Layer.provide(Layer.mock(DarwinNotifications, { register })), Layer.provideMerge(Ffi.layer)))('DarwinHost of scripted frameworks', (suite) => {
    suite.effect(
        'names each pressure level the kernel and IOKit report',
        Effect.fnUntraced(function* () {
            const [{ memory }, host] = yield* Effect.all([supplyPressure, DarwinHost]);
            assert.deepStrictEqual(yield* host.pressure, { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 34 }, thermal: 'kOSThermalPressureLevelHeavy', loadAdvisory: { cpu: 'kIOSystemLoadAdvisoryLevelBad', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: true });
            assert.sameDeepMembers(
                memory.mock.calls.map(([name]) => name),
                ['kern.memorystatus_level', 'kern.memorystatus_vm_pressure_level'],
            );
        }),
    );

    suite.effect(
        'refuses a memory pressure level the kernel headers do not define',
        Effect.fnUntraced(function* () {
            const [{ functions }, host] = yield* Effect.all([Ffi, DarwinHost]);
            vi.spyOn(functions, 'sysctlbyname').mockImplementation((_name, value) => {
                assertInstanceOf(value, Int32Array);
                value.set([99]);
                return 0;
            });
            assert.include((yield* Effect.flip(host.memory)).reason, { _tag: 'InvalidData', method: 'memory', pathOrDescriptor: 'kern.memorystatus_vm_pressure_level' });
        }),
    );

    suite.effect(
        'names each field of the power sources and the adapter',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* readPower(1800, { Watts: 96 }), {
                provider: 'kIOPMACPowerKey',
                batteryWarningLevel: 'kIOPSLowBatteryWarningEarly',
                timeRemaining: Option.some(Duration.minutes(30)),
                sources: [{ kIOPSNameKey: 'InternalBattery-0', kIOPSCurrentCapacityKey: 85 }, { kIOPSNameKey: 'Desk UPS' }],
                adapter: Option.some({ kIOPSPowerAdapterWattsKey: 96 }),
            });
        }),
    );

    suite.effect.each([
        { name: 'unknown', estimate: -1, remaining: Option.none() },
        { name: 'unlimited', estimate: -2, remaining: Option.some(Duration.infinity) },
        { name: 'zero', estimate: 0, remaining: Option.some(Duration.zero) },
    ])(
        'reads $name time remaining from a power source without an adapter',
        Effect.fnUntraced(function* ({ estimate, remaining }) {
            const read = yield* readPower(estimate);
            assert.deepStrictEqual({ remaining: read.timeRemaining, adapter: read.adapter }, { remaining, adapter: Option.none() });
        }),
    );

    suite.effect.each([-5, Number.NaN, Number.POSITIVE_INFINITY])(
        'refuses an unrecognized IOKit time of %s seconds',
        Effect.fnUntraced(function* (estimate) {
            assert.include((yield* Effect.flip(readPower(estimate))).reason, { _tag: 'InvalidData', method: 'power' });
        }),
    );
});
