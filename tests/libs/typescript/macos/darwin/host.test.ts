import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { DarwinHost } from '@rasm/darwin/host';
import { DarwinNotifications } from '@rasm/darwin/notifications';
import { sdk } from '@rasm/darwin/sdk';
import { Duration, Effect, Layer, Option, Schema, Stream } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePointer = Schema.decodeUnknownSync(Schema.BigInt);

// --- [FIXTURES] ------------------------------------------------------------------------

const readPower = Effect.fnUntraced(function* (estimate: number, adapter?: Parameters<Ffi['Service']['createValue']>[0]) {
    const [{ functions, createValue }, stack, host] = yield* Effect.all([Ffi, Ffi.scopedStack, DarwinHost]);
    const create = (value: NonNullable<typeof adapter>) => Effect.fromResult(createValue(value, stack));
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

layer(Layer.mergeAll(DarwinHost.layer, nodeServices), { excludeTestServices: true })('DarwinHost of this machine', (suite) => {
    suite.effect(
        'streams a first state that agrees with `pmset` on what powers the machine',
        Effect.fnUntraced(function* () {
            const { changes } = yield* DarwinHost;
            const { power } = yield* changes.pipe(Stream.runHead, Effect.flatMap(Effect.fromOption));
            const { stdout, exitCode } = yield* ChildProcess.make('pmset', ['-g', 'ps'], { stderr: 'inherit' });
            const listed = yield* stdout.pipe(Stream.decodeText, Stream.mkString);
            assert.strictEqual(yield* exitCode, 0);
            assert.include(listed, `Now drawing from '${sdk.strings.IOPSGetProvidingPowerSourceType[power.provider]}'`);
            assert.deepStrictEqual(
                power.sources.map(({ kIOPSNameKey }) => kIOPSNameKey),
                Array.from(listed.matchAll(/^ -(?<name>.+) \(id=/gmv), ({ groups }) => groups?.['name']),
            );
        }),
    );
});

layer(DarwinHost.layerNoDeps.pipe(Layer.provide(Layer.mock(DarwinNotifications, { register: (name) => Effect.succeed({ state: Effect.succeed(name === 'com.apple.system.thermalpressurelevel' ? 2n : 0n), setState: () => Effect.void, check: Effect.succeed(false) }) })), Layer.provideMerge(Ffi.layer)))(
    'DarwinHost of scripted frameworks',
    (suite) => {
        suite.effect(
            'names each pressure level the kernel and IOKit report',
            Effect.fnUntraced(function* () {
                const [{ functions, createValue }, stack, host] = yield* Effect.all([Ffi, Ffi.scopedStack, DarwinHost]);
                const loadAdvisory = yield* Effect.fromResult(createValue({ cpu: 1, battery: 3 }, stack));
                const queried = vi.spyOn(functions, 'sysctlbyname').mockImplementation((name, value) => {
                    assertInstanceOf(value, Int32Array);
                    value.set([name === 'kern.memorystatus_vm_pressure_level' ? 2 : 34]);
                    return 0;
                });
                vi.spyOn(functions, 'darwin_low_power_mode_read').mockReturnValue(1);
                vi.spyOn(functions, 'IOCopySystemLoadAdvisoryDetailed').mockReturnValue(functions.CFRetain(loadAdvisory));
                assert.deepStrictEqual(yield* host.pressure, { memory: { pressure: 'DISPATCH_MEMORYPRESSURE_WARN', freePercentage: 34 }, thermal: 'kOSThermalPressureLevelHeavy', loadAdvisory: { cpu: 'kIOSystemLoadAdvisoryLevelBad', battery: 'kIOSystemLoadAdvisoryLevelGreat' }, lowPowerMode: true });
                assert.sameDeepMembers(
                    queried.mock.calls.map(([name]) => name),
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
    },
);
