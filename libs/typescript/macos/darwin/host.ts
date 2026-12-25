import { Context, Duration, Effect, Layer, Match, Option, PlatformError, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Ffi } from '#/ffi';
import { DarwinNotifications } from '#/notifications';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

class DarwinHost extends Context.Service<DarwinHost>()('@rasm/darwin/host/DarwinHost', {
    make: Effect.gen(function* () {
        const [{ functions, checkErrno, adopt, create, readElements, readPropertyList, readDictionary }, notifications] = yield* Effect.all([Ffi, DarwinNotifications]);
        const { notify, IOPSGetProvidingPowerSourceType, IOPSGetPowerSourceDescription, IOPSCopyExternalPowerAdapterDetails } = sdk.strings;
        const { dispatch_source_memorypressure_flags_t, OSThermalPressureLevel, IOSystemLoadAdvisoryLevel, IOPSLowBatteryWarningLevel } = sdk.enumerations;
        const module: string = DarwinHost.key;
        const call = Ffi.describeCall(module);
        const sysctl = (name: string) =>
            Effect.suspend(() => {
                const value = new Int32Array(1);
                return checkErrno(call('memory', functions.sysctlbyname, name), () => functions.sysctlbyname(name, value, BigUint64Array.of(BigInt(value.byteLength)), null, 0n)).pipe(Effect.map(() => value[0] ?? 0));
            });
        const readers = {
            memory: Effect.all({ pressure: sysctl('kern.memorystatus_vm_pressure_level').pipe(Effect.flatMap((level) => Ffi.decodeEnum(dispatch_source_memorypressure_flags_t, level, call('memory', functions.sysctlbyname, 'kern.memorystatus_vm_pressure_level')))), freePercentage: sysctl('kern.memorystatus_level') }),
            thermal: Effect.scoped(
                notifications.register(notify.kOSThermalNotificationPressureLevelName).pipe(
                    Effect.flatMap(({ state }) => state),
                    Effect.flatMap((level) => Ffi.decodeEnum(OSThermalPressureLevel, Number(level), call('thermal', functions.notify_get_state, notify.kOSThermalNotificationPressureLevelName))),
                ),
            ),
            loadAdvisory: Effect.gen(function* () {
                const called = call('loadAdvisory', functions.IOCopySystemLoadAdvisoryDetailed);
                const detailed = yield* Effect.fromResult(create(yield* Ffi.scopedStack, called, functions.IOCopySystemLoadAdvisoryDetailed));
                const levels = yield* decodeAdvisory(Option.getOrUndefined(readPropertyList(detailed))).pipe(Effect.mapError((cause) => Ffi.invalidError(called, cause)));
                return yield* Effect.all(Record.map(levels, (level, factor) => Ffi.decodeEnum(IOSystemLoadAdvisoryLevel, level, { ...called, pathOrDescriptor: factor })));
            }).pipe(Effect.scoped),
            lowPowerMode: Effect.sync(() => functions.darwin_low_power_mode_read() !== 0),
            power: Effect.gen(function* () {
                const stack = yield* Ffi.scopedStack;
                const blob = yield* Effect.fromResult(create(stack, call('power'), functions.IOPSCopyPowerSourcesInfo));
                const list = yield* Effect.fromResult(create(stack, call('power'), functions.IOPSCopyPowerSourcesList, blob));
                const provider = yield* Effect.fromOption(Option.filter(readPropertyList(functions.IOPSGetProvidingPowerSourceType(blob)), Predicate.isString), () => Ffi.invalidError(call('power', functions.IOPSGetProvidingPowerSourceType), 'returned no CFString'));
                return {
                    provider: yield* Ffi.decodeEnum(IOPSGetProvidingPowerSourceType, provider, call('power', functions.IOPSGetProvidingPowerSourceType)),
                    batteryWarningLevel: yield* Ffi.decodeEnum(IOPSLowBatteryWarningLevel, functions.IOPSGetBatteryWarningLevel(), call('power', functions.IOPSGetBatteryWarningLevel)),
                    timeRemaining: yield* Match.value(functions.IOPSGetTimeRemainingEstimate()).pipe(
                        Match.when(sdk.constants.kIOPSTimeRemainingUnknown, () => Effect.succeedNone),
                        Match.when(sdk.constants.kIOPSTimeRemainingUnlimited, () => Effect.succeedSome(Duration.infinity)),
                        Match.when(
                            (seconds) => Number.isFinite(seconds) && seconds >= 0,
                            (seconds) => Effect.succeedSome(Duration.seconds(seconds)),
                        ),
                        Match.orElse((seconds) => Effect.fail(Ffi.invalidError(call('power', functions.IOPSGetTimeRemainingEstimate), `invalid time remaining ${seconds}`))),
                    ),
                    sources: yield* Effect.all(readElements(list, (source) => readDictionary(functions.IOPSGetPowerSourceDescription(blob, source), IOPSGetPowerSourceDescription, call('power', functions.IOPSGetPowerSourceDescription)))),
                    adapter: yield* adopt(stack, functions.IOPSCopyExternalPowerAdapterDetails()).pipe(
                        Option.map((details) => readDictionary(details, IOPSCopyExternalPowerAdapterDetails, call('power', functions.IOPSCopyExternalPowerAdapterDetails))),
                        Effect.transposeOption,
                    ),
                };
            }).pipe(Effect.scoped),
        };
        const pressure = Effect.all(Struct.omit(readers, ['power']));
        const state = Effect.all(readers);
        const watchState = <A, E>(method: string, names: readonly string[], read: Effect.Effect<A, E>) =>
            Stream.unwrap(
                Effect.gen(function* () {
                    const relayName = `${module}/${SecureRandom.uuidV7Unsafe()}`;
                    const posted = yield* notifications.watch([relayName, ...names]);
                    yield* Effect.acquireRelease(Effect.sync(() => functions.darwin_low_power_mode_observe(relayName)).pipe(Effect.filterOrFail(Predicate.isTruthy, () => PlatformError.systemError({ _tag: 'BadResource', ...call(method, functions.darwin_low_power_mode_observe, relayName) }))), (observer) =>
                        Effect.sync(() => functions.darwin_low_power_mode_stop(observer)),
                    );
                    yield* notifications.relay(relayName, { _tag: 'MemoryPressure', levels: Struct.keys(dispatch_source_memorypressure_flags_t) });
                    return read.pipe(Stream.fromEffect, Stream.concat(Stream.mapEffect(posted, () => read)), Stream.changes);
                }),
            );
        return { ...readers, pressure, state, pressureChanges: watchState('pressureChanges', [notify.kIOSystemLoadAdvisoryNotifyName, notify.kOSThermalNotificationPressureLevelName], pressure), changes: watchState('changes', Record.values(notify), state) };
    }),
}) {
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide([DarwinNotifications.layer, Ffi.layer]));
    static readonly Pressure = Schema.Struct({
        memory: Schema.Struct({ pressure: Schema.Literals(Struct.keys(sdk.enumerations.dispatch_source_memorypressure_flags_t)), freePercentage: Schema.Natural }),
        thermal: Schema.Literals(Struct.keys(sdk.enumerations.OSThermalPressureLevel)),
        loadAdvisory: Schema.Record(Schema.String, Schema.Literals(Struct.keys(sdk.enumerations.IOSystemLoadAdvisoryLevel))),
        lowPowerMode: Schema.Boolean,
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAdvisory = Schema.decodeUnknownEffect(Schema.Record(Schema.String, Schema.Int));

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinHost };
