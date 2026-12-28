import { Context, Duration, Effect, Layer, Match, Option, PlatformError, Predicate, Record, Result, Schema, Scope, Stream, Struct } from 'effect';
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
        const thermalRegistration = yield* notifications.register(notify.kOSThermalNotificationPressureLevelName).pipe(Scope.provide(yield* Effect.scope), Effect.cached);
        const readers = {
            memory: Effect.all({ pressure: sysctl('kern.memorystatus_vm_pressure_level').pipe(Effect.flatMap((level) => Ffi.decodeEnum(dispatch_source_memorypressure_flags_t, level, call('memory', functions.sysctlbyname, 'kern.memorystatus_vm_pressure_level')))), freePercentage: sysctl('kern.memorystatus_level') }),
            thermal: thermalRegistration.pipe(
                Effect.flatMap(({ state }) => state),
                Effect.flatMap((level) => Ffi.decodeEnum(OSThermalPressureLevel, Number(level), call('thermal', functions.notify_get_state, notify.kOSThermalNotificationPressureLevelName))),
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
        const signals = { memory: Effect.result(readers.memory), thermal: Effect.result(readers.thermal), loadAdvisory: Effect.result(readers.loadAdvisory), lowPowerMode: readers.lowPowerMode };
        const snapshot = Effect.all(signals);
        const full = Effect.all({ ...signals, power: readers.power });
        const report = ({ lowPowerMode, ...levels }: Effect.Success<typeof snapshot>) => {
            const { memory, thermal, loadAdvisory } = levels;
            const failures = Record.map(Record.getFailures<string, unknown, PlatformError.PlatformError>(levels), (error) => error.message);
            return {
                lowPowerMode,
                ...(Result.isSuccess(memory) && { memory: memory.success }),
                ...(Result.isSuccess(thermal) && { thermal: thermal.success }),
                ...(Result.isSuccess(loadAdvisory) && { loadAdvisory: loadAdvisory.success }),
                ...(!Record.isEmptyRecord(failures) && { failures }),
            };
        };
        const withPower = ({ power, ...levels }: Effect.Success<typeof full>) => ({ ...report(levels), power });
        const watchState = <A extends Effect.Success<typeof snapshot>, E>(method: string, names: readonly string[], read: Effect.Effect<A, E>) =>
            Stream.unwrap(
                Effect.gen(function* () {
                    const relay = `${module}/${SecureRandom.uuidV7Unsafe()}`;
                    const memory = `${relay}/memory`;
                    const updates: Record.ReadonlyRecord<string, Effect.Effect<Partial<Effect.Success<typeof full>>>> = {
                        [memory]: Effect.bindTo(signals.memory, 'memory'),
                        [relay]: Effect.bindTo(signals.lowPowerMode, 'lowPowerMode'),
                        [notify.kIOSystemLoadAdvisoryNotifyName]: Effect.bindTo(signals.loadAdvisory, 'loadAdvisory'),
                        [notify.kOSThermalNotificationPressureLevelName]: Effect.bindTo(signals.thermal, 'thermal'),
                    };
                    const posted = yield* notifications.watch([memory, relay, ...names]);
                    yield* Effect.acquireRelease(Effect.sync(() => functions.darwin_low_power_mode_observe(relay)).pipe(Effect.filterOrFail(Predicate.isTruthy, () => PlatformError.systemError({ _tag: 'BadResource', ...call(method, functions.darwin_low_power_mode_observe, relay) }))), (observer) =>
                        Effect.sync(() => functions.darwin_low_power_mode_stop(observer)),
                    );
                    yield* notifications.relay(memory, { _tag: 'MemoryPressure', levels: Struct.keys(dispatch_source_memorypressure_flags_t) });
                    const initial = yield* read;
                    const power = Effect.bindTo(readers.power, 'power');
                    return posted.pipe(Stream.scanEffect(() => initial, (current, name) => Effect.map(updates[name] ?? power, (patch) => ({ ...current, ...patch }))));
                }),
            );
        return {
            ...readers,
            pressure: Effect.map(snapshot, report),
            state: Effect.map(full, withPower),
            pressureChanges: watchState('pressureChanges', [notify.kIOSystemLoadAdvisoryNotifyName, notify.kOSThermalNotificationPressureLevelName], snapshot).pipe(Stream.map(report), Stream.changes),
            changes: watchState('changes', Record.values(notify), full).pipe(Stream.map(withPower), Stream.changes),
        };
    }),
}) {
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide([DarwinNotifications.layer, Ffi.layer]));
    static readonly Pressure = Schema.Struct({
        memory: Schema.optionalKey(Schema.Struct({ pressure: Schema.Literals(Struct.keys(sdk.enumerations.dispatch_source_memorypressure_flags_t)), freePercentage: Schema.Natural })),
        thermal: Schema.optionalKey(Schema.Literals(Struct.keys(sdk.enumerations.OSThermalPressureLevel))),
        loadAdvisory: Schema.optionalKey(Schema.Record(Schema.String, Schema.Literals(Struct.keys(sdk.enumerations.IOSystemLoadAdvisoryLevel)))),
        lowPowerMode: Schema.Boolean,
        failures: Schema.optionalKey(Schema.Struct(Struct.Record(['memory', 'thermal', 'loadAdvisory'], Schema.optionalKey(Schema.String)))),
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAdvisory = Schema.decodeUnknownEffect(Schema.Record(Schema.String, Schema.Int));

// --- [EXPORTS] -------------------------------------------------------------------------

export { DarwinHost };
