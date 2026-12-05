import { Array, Context, Duration, Effect, Layer, Option, PlatformError, Predicate, Record, Schema, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { CoreFoundation } from '#/core-foundation';
import { Ffi } from '#/ffi';
import { DarwinNotification } from '#/notification';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Parameters<Ffi['Service']['failPosix']>[0];

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALL_PRESSURES = Array.reduce(Record.values(sdk.enumerations.dispatch_source_memorypressure_flags_t), 0n, (bits, flag) => {
    const bit = BigInt(flag);
    return bits | bit;
});

// --- [MODELS] --------------------------------------------------------------------------

const Advisory = Schema.Record(Schema.String, Schema.Int);

// --- [SERVICES] ------------------------------------------------------------------------

class Host extends Context.Service<Host>()('@rasm/darwin/host', {
    make: Effect.gen(function* () {
        const [{ native, symbols, send, failPosix }, cf, notification, random] = yield* Effect.all([Ffi, CoreFoundation, DarwinNotification, SecureRandom.SecureRandom]);
        const { DISPATCH_QUEUE_PRIORITY_DEFAULT } = sdk.constants;
        const { dispatch_source_memorypressure_flags_t: pressures, OSThermalPressureLevel, IOSystemLoadAdvisoryLevel, IOPSLowBatteryWarningLevel } = sdk.enumerations;
        const { notify, IOPSGetProvidingPowerSourceType, IOPSGetPowerSourceDescription, IOPSCopyExternalPowerAdapterDetails } = sdk.strings;
        const moduleKey = (): string => Host.key;
        const call = (method: string, syscall: string, pathOrDescriptor?: string): Call => ({ module: moduleKey(), method, syscall, pathOrDescriptor });
        const thermal = notify.kOSThermalNotificationPressureLevelName;
        const processInfo = send['NSProcessInfo.processInfo']();
        if (processInfo === 0n) {
            return yield* PlatformError.systemError({ _tag: 'NotFound', ...call('make', 'objc_msgSend', 'NSProcessInfo.processInfo') });
        }
        const readInt32Sysctl = (name: string) =>
            Effect.suspend(() => {
                const value = new Int32Array(1);
                const length = BigUint64Array.of(BigInt(value.byteLength));
                if (native.sysctlbyname(name, value, length, null, 0n) !== 0) {
                    return failPosix(call('memory', 'sysctlbyname', name));
                }
                const [read = 0n] = length;
                return read === BigInt(value.byteLength) ? Effect.succeed(value[0] ?? 0) : PlatformError.systemError({ _tag: 'InvalidData', ...call('memory', 'sysctlbyname', name), description: `sysctlbyname wrote ${read} of ${value.byteLength} bytes` });
            });
        const cancelSource = (source: bigint) =>
            Effect.sync(() => {
                native.dispatch_source_cancel(source);
                native.dispatch_release(source);
            });
        const acquirePressureSource = (method: string, bridge: string) =>
            Effect.acquireRelease(
                Effect.suspend(() => {
                    const context = native.strdup(bridge);
                    if (context === 0n) {
                        return failPosix(call(method, 'strdup', bridge));
                    }
                    const { _dispatch_source_type_memorypressure: memoryPressureType } = symbols;
                    const source = native.dispatch_source_create(memoryPressureType, 0n, ALL_PRESSURES, native.dispatch_get_global_queue(BigInt(DISPATCH_QUEUE_PRIORITY_DEFAULT), 0n));
                    if (source === 0n) {
                        native.free(context);
                        return PlatformError.systemError({ _tag: 'Unknown', ...call(method, 'dispatch_source_create', bridge) });
                    }
                    native.dispatch_set_context(source, context);
                    native.dispatch_set_finalizer_f(source, native.free.pointer);
                    native.dispatch_source_set_event_handler_f(source, native.notify_post.pointer);
                    native.dispatch_activate(source);
                    return Effect.succeed(source);
                }),
                cancelSource,
            );
        const readers = {
            memory: Effect.all({
                pressure: readInt32Sysctl('kern.memorystatus_vm_pressure_level').pipe(Effect.flatMap((level) => Ffi.decodeEnum(pressures, level, call('memory', 'sysctlbyname', 'kern.memorystatus_vm_pressure_level')))),
                freePercentage: readInt32Sysctl('kern.memorystatus_level'),
            }),
            thermal: Effect.scoped(
                notification.register(thermal).pipe(
                    Effect.flatMap(({ state }) => state),
                    Effect.flatMap((level) => Ffi.decodeEnum(OSThermalPressureLevel, Number(level), call('thermal', 'notify_get_state', thermal))),
                ),
            ),
            advisory: Effect.gen(function* () {
                const stack = yield* Ffi.scopedStack;
                const detailed = native.IOCopySystemLoadAdvisoryDetailed();
                if (detailed === 0n) {
                    return yield* PlatformError.systemError({ _tag: 'Unknown', ...call('advisory', 'IOCopySystemLoadAdvisoryDetailed') });
                }
                const levels = yield* cf.readValue(stack.adopt(detailed, native.CFRelease)).pipe(Option.getOrUndefined, Schema.decodeUnknownEffect(Advisory));
                return yield* Effect.all(Record.map(levels, (level, factor) => Ffi.decodeEnum(IOSystemLoadAdvisoryLevel, level, call('advisory', 'IOCopySystemLoadAdvisoryDetailed', factor))));
            }).pipe(Effect.scoped),
            lowPowerMode: Effect.sync(() => send.isLowPowerModeEnabled(processInfo) !== 0),
            power: Effect.gen(function* () {
                const stack = yield* Ffi.scopedStack;
                const blob = native.IOPSCopyPowerSourcesInfo();
                if (blob === 0n) {
                    return yield* PlatformError.systemError({ _tag: 'Unknown', ...call('power', 'IOPSCopyPowerSourcesInfo') });
                }
                stack.adopt(blob, native.CFRelease);
                const rawList = native.IOPSCopyPowerSourcesList(blob);
                if (rawList === 0n) {
                    return yield* PlatformError.systemError({ _tag: 'Unknown', ...call('power', 'IOPSCopyPowerSourcesList') });
                }
                const list = stack.adopt(rawList, native.CFRelease);
                const count = Number(native.CFArrayGetCount(list));
                const descriptions = count > 0 ? Array.makeBy(count, (index) => native.IOPSGetPowerSourceDescription(blob, native.CFArrayGetValueAtIndex(list, index))) : [];
                const sources = yield* Effect.forEach(descriptions, (description) => cf.readDictionary(description, IOPSGetPowerSourceDescription, call('power', 'IOPSGetPowerSourceDescription')));
                const type = yield* Effect.fromOption(cf.readValue(native.IOPSGetProvidingPowerSourceType(blob)).pipe(Option.filter(Predicate.isString)), () => PlatformError.systemError({ _tag: 'InvalidData', ...call('power', 'IOPSGetProvidingPowerSourceType'), description: 'returned no CFString' }));
                const rawAdapter = native.IOPSCopyExternalPowerAdapterDetails();
                const adapter = rawAdapter === 0n ? Option.none() : Option.some(yield* cf.readDictionary(stack.adopt(rawAdapter, native.CFRelease), IOPSCopyExternalPowerAdapterDetails, call('power', 'IOPSCopyExternalPowerAdapterDetails')));
                return {
                    providing: yield* Ffi.decodeEnum(IOPSGetProvidingPowerSourceType, type, call('power', 'IOPSGetProvidingPowerSourceType')),
                    warning: yield* Ffi.decodeEnum(IOPSLowBatteryWarningLevel, native.IOPSGetBatteryWarningLevel(), call('power', 'IOPSGetBatteryWarningLevel')),
                    remaining: yield* decodeRemaining(native.IOPSGetTimeRemainingEstimate(), call('power', 'IOPSGetTimeRemainingEstimate')),
                    sources,
                    adapter,
                };
            }).pipe(Effect.scoped),
        };
        const pressure = Effect.all({ memory: readers.memory, thermal: readers.thermal, advisory: readers.advisory, lowPowerMode: readers.lowPowerMode });
        const state = Effect.all(readers);
        const observe = <A, E>(method: string, names: readonly string[], read: Effect.Effect<A, E>) =>
            Stream.unwrap(
                Effect.gen(function* () {
                    const bridge = `${moduleKey()}/${yield* random.uuidV7()}`;
                    const posted = yield* notification.watch([bridge, 'com.apple.system.lowpowermode', ...names]);
                    yield* acquirePressureSource(method, bridge);
                    return Stream.concat(
                        Stream.fromEffect(read),
                        Stream.mapEffect(posted, () => read),
                    ).pipe(Stream.changes);
                }),
            );
        const pressureChanges = observe('pressureChanges', [notify.kIOSystemLoadAdvisoryNotifyName, thermal], pressure);
        const changes = observe('changes', Record.values(notify), state);
        return { ...readers, pressure, state, pressureChanges, changes };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide([CoreFoundation.layer, DarwinNotification.layer, Ffi.layer]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRemaining = (seconds: number, called: Call): Effect.Effect<Option.Option<Duration.Duration>, PlatformError.PlatformError> => {
    if (seconds === sdk.constants.kIOPSTimeRemainingUnknown) {
        return Effect.succeedNone;
    }
    if (seconds === sdk.constants.kIOPSTimeRemainingUnlimited) {
        return Effect.succeedSome(Duration.infinity);
    }
    return Number.isFinite(seconds) && seconds >= 0 ? Effect.succeedSome(Duration.seconds(seconds)) : PlatformError.systemError({ _tag: 'InvalidData', ...called, description: `invalid time remaining ${seconds}` });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
