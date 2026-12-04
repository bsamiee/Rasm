import { Context, Duration, Effect, Function, Layer, Match, Option, PlatformError, Record, Schema, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { CoreFoundation } from '#/core-foundation';
import { Ffi } from '#/ffi';
import { DarwinNotification } from '#/notify';
import { sdk } from '#/sdk';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOW_POWER_MODE = 'com.apple.system.lowpowermode';

// --- [MODELS] --------------------------------------------------------------------------

const Advisory = Schema.Record(Schema.String, Schema.Int);

// --- [SERVICES] ------------------------------------------------------------------------

class Host extends Context.Service<Host>()('@rasm/darwin/host', {
    make: Effect.gen(function* () {
        const [{ native, symbols, send, failPosix }, cf, notification, random] = yield* Effect.all([Ffi, CoreFoundation, DarwinNotification, SecureRandom.SecureRandom]);
        const { DISPATCH_QUEUE_PRIORITY_DEFAULT, kIOPSTimeRemainingUnknown, kIOPSTimeRemainingUnlimited } = sdk.constants;
        const { dispatch_source_memorypressure_flags_t: pressures, OSThermalPressureLevel, IOSystemLoadAdvisoryLevel, IOPSLowBatteryWarningLevel } = sdk.enumerations;
        const { notify, IOPSGetProvidingPowerSourceType, IOPSGetPowerSourceDescription, IOPSCopyExternalPowerAdapterDetails } = sdk.strings;
        const call = (method: string, syscall: string, pathOrDescriptor?: string): Parameters<Ffi['Service']['failPosix']>[0] => ({ module: Host.key, method, syscall, pathOrDescriptor });
        const thermal = notify.kOSThermalNotificationPressureLevelName;
        const processInfo = send['NSProcessInfo.processInfo']();
        yield* Effect.when(PlatformError.systemError({ _tag: 'NotFound', ...call('make', 'objc_getClass', 'NSProcessInfo') }), Effect.succeed(processInfo === 0n));
        const memory = <A, E>(name: string, decode: (value: number, called: Parameters<Ffi['Service']['failPosix']>[0]) => Effect.Effect<A, E>) => {
            const called = call('memory', 'sysctlbyname', name);
            return Effect.suspend(() => {
                const value = new Int32Array(1);
                return native.sysctlbyname(name, value, BigUint64Array.of(BigInt(value.byteLength)), null, 0n) === 0 ? Effect.succeed(value[0] ?? 0) : failPosix(called);
            }).pipe(Effect.flatMap((value) => decode(value, called)));
        };
        const readers = {
            memory: Effect.all({
                pressure: memory('kern.memorystatus_vm_pressure_level', (level, called) => Ffi.decodeEnum(pressures, level, called)),
                freePercentage: memory('kern.memorystatus_level', Effect.succeed),
            }),
            thermal: Effect.scoped(
                notification.register(thermal).pipe(
                    Effect.flatMap(({ state }) => state),
                    Effect.flatMap((level) => Ffi.decodeEnum(OSThermalPressureLevel, Number(level), call('thermal', 'notify_get_state', thermal))),
                ),
            ),
            advisory: Effect.gen(function* () {
                using stack = new DisposableStack();
                const detailed = native.IOCopySystemLoadAdvisoryDetailed();
                if (detailed === 0n) {
                    return yield* PlatformError.systemError({ _tag: 'Unknown', ...call('advisory', 'IOCopySystemLoadAdvisoryDetailed') });
                }
                const levels = yield* cf.readValue(stack.adopt(detailed, native.CFRelease)).pipe(Option.getOrUndefined, Schema.decodeUnknownEffect(Advisory));
                return yield* Effect.all(Record.map(levels, (level, factor) => Ffi.decodeEnum(IOSystemLoadAdvisoryLevel, level, call('advisory', 'IOCopySystemLoadAdvisoryDetailed', factor))));
            }),
            lowPowerMode: Effect.sync(() => send.isLowPowerModeEnabled(processInfo) === 1),
            power: Effect.gen(function* () {
                using stack = new DisposableStack();
                const blob = native.IOPSCopyPowerSourcesInfo();
                if (blob === 0n) {
                    return yield* PlatformError.systemError({ _tag: 'Unknown', ...call('power', 'IOPSCopyPowerSourcesInfo') });
                }
                stack.adopt(blob, native.CFRelease);
                const list = stack.adopt(native.IOPSCopyPowerSourcesList(blob), native.CFRelease);
                const sources = yield* Effect.forEach(
                    Array.from({ length: Number(native.CFArrayGetCount(list)) }, (_, index) => native.IOPSGetPowerSourceDescription(blob, native.CFArrayGetValueAtIndex(list, index))),
                    (description) => cf.readDictionary(description, IOPSGetPowerSourceDescription, call('power', 'IOPSGetPowerSourceDescription')),
                );
                const type = yield* cf.readValue(native.IOPSGetProvidingPowerSourceType(blob)).pipe(Option.getOrUndefined, Schema.decodeUnknownEffect(Schema.String));
                return {
                    providing: yield* Ffi.decodeEnum(IOPSGetProvidingPowerSourceType, type, call('power', 'IOPSGetProvidingPowerSourceType')),
                    warning: yield* Ffi.decodeEnum(IOPSLowBatteryWarningLevel, native.IOPSGetBatteryWarningLevel(), call('power', 'IOPSGetBatteryWarningLevel')),
                    remaining: Match.value(native.IOPSGetTimeRemainingEstimate()).pipe(
                        Match.when(kIOPSTimeRemainingUnknown, () => Option.none<Duration.Duration>()),
                        Match.when(kIOPSTimeRemainingUnlimited, () => Option.some(Duration.infinity)),
                        Match.orElse((seconds) => Option.some(Duration.seconds(seconds))),
                    ),
                    sources,
                    adapter: yield* Option.liftPredicate(native.IOPSCopyExternalPowerAdapterDetails(), (held) => held !== 0n).pipe(
                        Option.map((held) => cf.readDictionary(stack.adopt(held, native.CFRelease), IOPSCopyExternalPowerAdapterDetails, call('power', 'IOPSCopyExternalPowerAdapterDetails'))),
                        Effect.transposeOption,
                    ),
                };
            }),
        };
        const state = Effect.all(readers);
        const changes = Stream.unwrap(
            Effect.gen(function* () {
                const bridge = `${call('changes', 'notify_post').module}/${yield* random.uuidV7()}`;
                const posted = yield* notification.notifications([bridge, LOW_POWER_MODE, ...Record.values(notify)]);
                const context = native.strdup(bridge);
                if (context === 0n) {
                    return yield* failPosix(call('changes', 'strdup', bridge));
                }
                const { _dispatch_source_type_memorypressure: memoryPressureType } = symbols;
                const allPressures = BigInt(Record.values(pressures).reduce((bits, flag) => bits + flag, 0));
                const source = native.dispatch_source_create(memoryPressureType, 0n, allPressures, native.dispatch_get_global_queue(BigInt(DISPATCH_QUEUE_PRIORITY_DEFAULT), 0n));
                if (source === 0n) {
                    native.free(context);
                    return yield* PlatformError.systemError({ _tag: 'Unknown', ...call('changes', 'dispatch_source_create', bridge) });
                }
                native.dispatch_set_context(source, context);
                native.dispatch_set_finalizer_f(source, native.free.pointer);
                native.dispatch_source_set_event_handler_f(source, native.notify_post.pointer);
                native.dispatch_activate(source);
                yield* Effect.sync(() => {
                    native.dispatch_source_cancel(source);
                    native.dispatch_release(source);
                }).pipe(Function.constant, Effect.addFinalizer);
                return Stream.concat(
                    Stream.fromEffect(state),
                    Stream.mapEffect(posted, () => state),
                ).pipe(Stream.changes);
            }),
        );
        return { ...readers, state, changes };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide([CoreFoundation.layer, DarwinNotification.layer, Ffi.layer]));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
