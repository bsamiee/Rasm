import { Array, Context, Duration, Effect, Layer, Match, Option, PlatformError, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Ffi } from '#/ffi';
import { CoreFoundation } from '#/frameworks/core-foundation';
import { DarwinNotification } from '#/notification';
import { sdk } from '#/sdk';

// --- [MODELS] --------------------------------------------------------------------------

const Advisory = Schema.Record(Schema.String, Schema.Int);
class Pressure extends Schema.Opaque<Pressure>()(
    Schema.Struct({
        memory: Schema.Struct({ pressure: Schema.Literals(Struct.keys(sdk.enumerations.dispatch_source_memorypressure_flags_t)), freePercentage: Schema.Natural }),
        thermal: Schema.Literals(Struct.keys(sdk.enumerations.OSThermalPressureLevel)),
        advisory: Schema.Record(Schema.String, Schema.Literals(Struct.keys(sdk.enumerations.IOSystemLoadAdvisoryLevel))),
        lowPowerMode: Schema.Boolean,
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

class Host extends Context.Service<Host>()('@rasm/darwin/host', {
    make: Effect.gen(function* () {
        const [{ functions, symbols, send, checkErrno }, cf, notification, random] = yield* Effect.all([Ffi, CoreFoundation, DarwinNotification, SecureRandom.SecureRandom]);
        const { _dispatch_source_type_memorypressure } = symbols;
        const { notify, IOPSGetProvidingPowerSourceType, IOPSGetPowerSourceDescription, IOPSCopyExternalPowerAdapterDetails } = sdk.strings;
        const { dispatch_source_memorypressure_flags_t, OSThermalPressureLevel, IOSystemLoadAdvisoryLevel, IOPSLowBatteryWarningLevel } = sdk.enumerations;
        const call = (method: string, syscall: { readonly name: string }, pathOrDescriptor?: string): Parameters<Ffi['Service']['failPosix']>[0] => ({ module: Host.key, method, syscall: syscall.name, pathOrDescriptor });
        const processInfo = send['NSProcessInfo.processInfo']();
        const sysctl = (name: string) =>
            Effect.suspend(() => {
                const value = new Int32Array(1);
                return checkErrno(call('memory', functions.sysctlbyname, name), () => functions.sysctlbyname(name, value, BigUint64Array.of(BigInt(value.byteLength)), null, 0n)).pipe(Effect.map(() => value[0] ?? 0));
            });
        const readers = {
            memory: Effect.all({
                pressure: sysctl('kern.memorystatus_vm_pressure_level').pipe(Effect.flatMap((level) => Ffi.decodeEnum(dispatch_source_memorypressure_flags_t, level, call('memory', functions.sysctlbyname, 'kern.memorystatus_vm_pressure_level')))),
                freePercentage: sysctl('kern.memorystatus_level'),
            }),
            thermal: Effect.scoped(
                notification.register(notify.kOSThermalNotificationPressureLevelName).pipe(
                    Effect.flatMap(({ state }) => state),
                    Effect.flatMap((level) => Ffi.decodeEnum(OSThermalPressureLevel, Number(level), call('thermal', functions.notify_get_state, notify.kOSThermalNotificationPressureLevelName))),
                ),
            ),
            advisory: Effect.gen(function* () {
                const detailed = yield* Effect.fromOption(cf.adopt(yield* Ffi.scopedStack, functions.IOCopySystemLoadAdvisoryDetailed()), () => PlatformError.systemError({ _tag: 'Unknown', ...call('advisory', functions.IOCopySystemLoadAdvisoryDetailed) }));
                const levels = yield* Schema.decodeUnknownEffect(Advisory)(cf.readValue(detailed).pipe(Option.getOrUndefined));
                return yield* Effect.all(Record.map(levels, (level, factor) => Ffi.decodeEnum(IOSystemLoadAdvisoryLevel, level, call('advisory', functions.IOCopySystemLoadAdvisoryDetailed, factor))));
            }).pipe(Effect.scoped),
            lowPowerMode: Effect.sync(() => send.isLowPowerModeEnabled(processInfo) !== 0),
            power: Effect.gen(function* () {
                const stack = yield* Ffi.scopedStack;
                const blob = yield* Effect.fromOption(cf.adopt(stack, functions.IOPSCopyPowerSourcesInfo()), () => PlatformError.systemError({ _tag: 'Unknown', ...call('power', functions.IOPSCopyPowerSourcesInfo) }));
                const list = yield* Effect.fromOption(cf.adopt(stack, functions.IOPSCopyPowerSourcesList(blob)), () => PlatformError.systemError({ _tag: 'Unknown', ...call('power', functions.IOPSCopyPowerSourcesList) }));
                const providing = yield* Effect.fromOption(Option.filter(cf.readValue(functions.IOPSGetProvidingPowerSourceType(blob)), Predicate.isString), () => PlatformError.systemError({ _tag: 'InvalidData', ...call('power', functions.IOPSGetProvidingPowerSourceType), description: 'returned no CFString' }));
                const remaining = functions.IOPSGetTimeRemainingEstimate();
                return {
                    providing: yield* Ffi.decodeEnum(IOPSGetProvidingPowerSourceType, providing, call('power', functions.IOPSGetProvidingPowerSourceType)),
                    warning: yield* Ffi.decodeEnum(IOPSLowBatteryWarningLevel, functions.IOPSGetBatteryWarningLevel(), call('power', functions.IOPSGetBatteryWarningLevel)),
                    remaining: yield* Match.value(remaining).pipe(
                        Match.when(sdk.constants.kIOPSTimeRemainingUnknown, () => Effect.succeedNone),
                        Match.when(sdk.constants.kIOPSTimeRemainingUnlimited, () => Effect.succeedSome(Duration.infinity)),
                        Match.when(
                            (seconds) => Number.isFinite(seconds) && seconds >= 0,
                            (seconds) => Effect.succeedSome(Duration.seconds(seconds)),
                        ),
                        Match.orElse((seconds) => Effect.fail(PlatformError.systemError({ _tag: 'InvalidData', ...call('power', functions.IOPSGetTimeRemainingEstimate), description: `invalid time remaining ${seconds}` }))),
                    ),
                    sources: yield* Effect.forEach(Array.allocate(Number(functions.CFArrayGetCount(list))).keys(), (index) =>
                        cf.readDictionary(functions.IOPSGetPowerSourceDescription(blob, functions.CFArrayGetValueAtIndex(list, index)), IOPSGetPowerSourceDescription, call('power', functions.IOPSGetPowerSourceDescription)),
                    ),
                    adapter: yield* cf.adopt(stack, functions.IOPSCopyExternalPowerAdapterDetails()).pipe(
                        Option.map((details) => cf.readDictionary(details, IOPSCopyExternalPowerAdapterDetails, call('power', functions.IOPSCopyExternalPowerAdapterDetails))),
                        Effect.transposeOption,
                    ),
                };
            }).pipe(Effect.scoped),
        };
        const pressure = Effect.all(Struct.omit(readers, ['power'])) satisfies Effect.Effect<Pressure, unknown>;
        const state = Effect.all(readers);
        const observe = <A, E>(method: string, names: readonly string[], read: Effect.Effect<A, E>) =>
            Stream.unwrap(
                Effect.gen(function* () {
                    const bridge = `${call(method, functions.strdup).module}/${yield* random.uuidV7()}`;
                    const posted = yield* notification.watch([bridge, 'com.apple.system.lowpowermode', ...names]);
                    yield* Effect.acquireRelease(
                        checkErrno(
                            call(method, functions.strdup, bridge),
                            () => functions.strdup(bridge),
                            (context) => context === 0n,
                        ).pipe(
                            Effect.map((context) => {
                                const source = functions.dispatch_source_create(
                                    _dispatch_source_type_memorypressure(),
                                    0n,
                                    Record.values(dispatch_source_memorypressure_flags_t)
                                        .map(BigInt)
                                        .reduce((bits, flag) => bits | flag, 0n),
                                    functions.dispatch_get_global_queue(BigInt(sdk.constants.DISPATCH_QUEUE_PRIORITY_DEFAULT), 0n),
                                );
                                functions.dispatch_set_context(source, context);
                                functions.dispatch_set_finalizer_f(source, functions.free.pointer);
                                functions.dispatch_source_set_event_handler_f(source, functions.notify_post.pointer);
                                functions.dispatch_activate(source);
                                return source;
                            }),
                        ),
                        (source) =>
                            Effect.sync(() => {
                                functions.dispatch_source_cancel(source);
                                functions.dispatch_release(source);
                            }),
                    );
                    return read.pipe(Stream.fromEffect, Stream.concat(Stream.mapEffect(posted, () => read)), Stream.changes);
                }),
            );
        return { ...readers, pressure, state, pressureChanges: observe('pressureChanges', [notify.kIOSystemLoadAdvisoryNotifyName, notify.kOSThermalNotificationPressureLevelName], pressure), changes: observe('changes', Record.values(notify), state) };
    }),
}) {
    static readonly Pressure = Pressure;
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide([CoreFoundation.layer, DarwinNotification.layer, Ffi.layer]));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
