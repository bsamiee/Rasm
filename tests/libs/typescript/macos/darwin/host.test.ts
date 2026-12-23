import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Host } from '@rasm/darwin/host';
import { Notifications } from '@rasm/darwin/notifications';
import { Duration, Effect, Layer, Option, Schema } from 'effect';
import { SecureRandom } from 'effect/crypto';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePointer = Schema.decodeUnknownSync(Schema.BigInt);

// --- [FIXTURES] ------------------------------------------------------------------------

const powered = Effect.fnUntraced(function* (estimate: number, adapter?: Parameters<CoreFoundation['Service']['createValue']>[0]) {
    const [{ functions }, cf, stack, host] = yield* Effect.all([Ffi, CoreFoundation, Ffi.scopedStack, Host]);
    const create = (value: NonNullable<typeof adapter>) => Effect.fromResult(cf.createValue(value, stack));
    const [snapshot, sources, providing] = yield* Effect.all([create('snapshot'), create([{ Name: 'InternalBattery-0', 'Current Capacity': 85 }, { Name: 'Desk UPS' }]), create('AC Power')]);
    vi.spyOn(functions, 'IOPSCopyPowerSourcesInfo').mockReturnValue(functions.CFRetain(snapshot));
    vi.spyOn(functions, 'IOPSCopyPowerSourcesList').mockReturnValue(functions.CFRetain(sources));
    vi.spyOn(functions, 'IOPSGetProvidingPowerSourceType').mockReturnValue(providing);
    vi.spyOn(functions, 'IOPSGetBatteryWarningLevel').mockReturnValue(2);
    vi.spyOn(functions, 'IOPSGetTimeRemainingEstimate').mockReturnValue(estimate);
    vi.spyOn(functions, 'IOPSGetPowerSourceDescription').mockImplementation((information, source) => {
        assert.strictEqual(information, snapshot);
        return decodePointer(source);
    });
    vi.spyOn(functions, 'IOPSCopyExternalPowerAdapterDetails').mockReturnValue(adapter === undefined ? 0n : functions.CFRetain(yield* create(adapter)));
    return yield* host.power;
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(
    Layer.effect(Host, Host.make).pipe(
        Layer.provide(Layer.mergeAll(SecureRandom.layerWebCrypto, Layer.mock(Notifications, { register: (name) => Effect.succeed({ state: Effect.succeed(name === 'com.apple.system.thermalpressurelevel' ? 2n : 0n), setState: () => Effect.void, check: Effect.succeed(false) }) }))),
        Layer.provideMerge(Layer.effect(CoreFoundation, CoreFoundation.make)),
        Layer.provideMerge(Layer.effect(Ffi, Ffi.make)),
    ),
)('Host', (suite) => {
    suite.effect(
        'names each pressure level the kernel and IOKit report',
        Effect.fnUntraced(function* () {
            const [{ functions }, cf, stack, host] = yield* Effect.all([Ffi, CoreFoundation, Ffi.scopedStack, Host]);
            const advisory = yield* Effect.fromResult(cf.createValue({ cpu: 1, battery: 3 }, stack));
            const queried = vi.spyOn(functions, 'sysctlbyname').mockImplementation((name, value) => {
                assertInstanceOf(value, Int32Array);
                value.set([name === 'kern.memorystatus_vm_pressure_level' ? 2 : 34]);
                return 0;
            });
            vi.spyOn(functions, 'darwin_low_power_mode_read').mockReturnValue(1);
            vi.spyOn(functions, 'IOCopySystemLoadAdvisoryDetailed').mockReturnValue(functions.CFRetain(advisory));
            assert.deepStrictEqual(yield* host.pressure, { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 34 }, thermal: 'kOSThermalPressureLevelHeavy', advisory: { cpu: 'kIOSystemLoadAdvisoryLevelBad', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: true });
            assert.sameDeepMembers(
                queried.mock.calls.map(([name]) => name),
                ['kern.memorystatus_level', 'kern.memorystatus_vm_pressure_level'],
            );
        }),
    );

    suite.effect(
        'refuses a memory pressure level the kernel headers do not define',
        Effect.fnUntraced(function* () {
            const [{ functions }, host] = yield* Effect.all([Ffi, Host]);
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
            assert.deepStrictEqual(yield* powered(1800, { Watts: 96 }), {
                providing: 'kIOPMACPowerKey',
                warning: 'kIOPSLowBatteryWarningEarly',
                remaining: Option.some(Duration.minutes(30)),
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
            const read = yield* powered(estimate);
            assert.deepStrictEqual({ remaining: read.remaining, adapter: read.adapter }, { remaining, adapter: Option.none() });
        }),
    );

    suite.effect.each([-5, Number.NaN, Number.POSITIVE_INFINITY])(
        'refuses an unrecognized IOKit time of %s seconds',
        Effect.fnUntraced(function* (estimate) {
            assert.include((yield* Effect.flip(powered(estimate))).reason, { _tag: 'InvalidData', method: 'power' });
        }),
    );
});
