import { Context, Duration, Effect, Layer, Match, Option, PlatformError, Record, Schema, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { CoreFoundation } from '#/core-foundation';
import { type Call, DarwinFfi, enumerator, mask, scopedStack } from '#/ffi';
import { DarwinNotification } from '#/notify';
import sdk from '#/sdk.json' with { type: 'json' };

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOW_POWER_MODE = 'com.apple.system.lowpowermode';

// --- [MODELS] --------------------------------------------------------------------------

const Advisory = Schema.Record(Schema.String, Schema.Int);

// --- [SERVICES] ------------------------------------------------------------------------

class Host extends Context.Service<Host>()('@rasm/darwin/host', {
    make: Effect.gen(function* () {
        const [{ ffi, lib, native, errno, refused }, cf, notification, random] = yield* Effect.all([DarwinFfi, CoreFoundation, DarwinNotification, SecureRandom.SecureRandom]);
        const { DISPATCH_QUEUE_PRIORITY_DEFAULT, kIOPSTimeRemainingUnknown, kIOPSTimeRemainingUnlimited } = sdk.constants;
        const { dispatch_source_memorypressure_flags_t: pressures, OSThermalPressureLevel, IOSystemLoadAdvisoryLevel, IOPSLowBatteryWarningLevel } = sdk.enumerations;
        const { IOPowerSources, IOPSGetProvidingPowerSourceType, IOPSGetPowerSourceDescription, IOPSCopyExternalPowerAdapterDetails, IOPMLib } = sdk.strings;
        const call = (method: string, syscall: string, pathOrDescriptor?: string): Call => ({ module: Host.key, method, syscall, pathOrDescriptor });
        const thermal = yield* Effect.fromNullishOr(ffi.toString(ffi.getUint64(lib.getSymbol('kOSThermalNotificationPressureLevelName'))));
        const processInfo = native.objc_msgSend(native.objc_getClass('NSProcessInfo'), native.sel_registerName('processInfo'));
        const lowPowerModeEnabled = lib.toFunction(lib.getSymbol('objc_msgSend'), { arguments: ['pointer', 'pointer'], return: 'bool' });
        const isLowPowerModeEnabled = native.sel_registerName('isLowPowerModeEnabled');
        yield* Effect.when(PlatformError.systemError({ _tag: 'NotFound', ...call('make', 'objc_getClass', 'NSProcessInfo') }), Effect.succeed(processInfo === 0n));
        const memory = <A, E>(name: string, decode: (value: number, called: Call) => Effect.Effect<A, E>) => {
            const called = call('memory', 'sysctlbyname', name);
            return Effect.suspend(() => {
                const value = new Int32Array(1);
                return native.sysctlbyname(name, value, BigUint64Array.of(BigInt(value.byteLength)), null, 0n) === 0 ? Effect.succeed(value[0] ?? 0) : refused(called);
            }).pipe(Effect.flatMap((value) => decode(value, called)));
        };
        const readers = {
            memory: Effect.all({
                pressure: memory('kern.memorystatus_vm_pressure_level', (level, called) => enumerator(pressures, level, called)),
                freePercentage: memory('kern.memorystatus_level', Effect.succeed),
            }),
            thermal: Effect.scoped(
                notification.register(thermal).pipe(
                    Effect.flatMap(({ state }) => state),
                    Effect.flatMap((level) => enumerator(OSThermalPressureLevel, Number(level), call('thermal', 'notify_get_state', thermal))),
                ),
            ),
            advisory: Effect.gen(function* () {
                using stack = new DisposableStack();
                const detailed = native.IOCopySystemLoadAdvisoryDetailed();
                if (detailed === 0n) {
                    return yield* PlatformError.systemError({ _tag: 'Unknown', ...call('advisory', 'IOCopySystemLoadAdvisoryDetailed') });
                }
                const levels = yield* Schema.decodeUnknownEffect(Advisory)(cf.readValue(stack.adopt(detailed, native.CFRelease)));
                return yield* Effect.all(Record.map(levels, (level, factor) => enumerator(IOSystemLoadAdvisoryLevel, level, call('advisory', 'IOCopySystemLoadAdvisoryDetailed', factor))));
            }),
            lowPowerMode: Effect.sync(() => lowPowerModeEnabled(processInfo, isLowPowerModeEnabled) === 1),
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
                const type = yield* Schema.decodeUnknownEffect(Schema.String)(cf.readValue(native.IOPSGetProvidingPowerSourceType(blob)));
                return {
                    providing: yield* enumerator(IOPSGetProvidingPowerSourceType, type, call('power', 'IOPSGetProvidingPowerSourceType')),
                    warning: yield* enumerator(IOPSLowBatteryWarningLevel, native.IOPSGetBatteryWarningLevel(), call('power', 'IOPSGetBatteryWarningLevel')),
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
                const posted = yield* notification.notifications([bridge, thermal, LOW_POWER_MODE, IOPMLib.kIOSystemLoadAdvisoryNotifyName, ...Record.values(IOPowerSources)]);
                const owned = yield* scopedStack;
                const context = native.strdup(bridge);
                if (context === 0n) {
                    return yield* refused(call('changes', 'strdup', bridge), errno());
                }
                const source = native.dispatch_source_create(lib.getSymbol('_dispatch_source_type_memorypressure'), 0n, BigInt(mask(pressures, Record.keys(pressures))), native.dispatch_get_global_queue(BigInt(DISPATCH_QUEUE_PRIORITY_DEFAULT), 0n));
                if (source === 0n) {
                    native.free(context);
                    return yield* PlatformError.systemError({ _tag: 'Unknown', ...call('changes', 'dispatch_source_create', bridge) });
                }
                native.dispatch_set_context(source, context);
                native.dispatch_set_finalizer_f(source, lib.getSymbol('free'));
                native.dispatch_source_set_event_handler_f(source, lib.getSymbol('notify_post'));
                native.dispatch_activate(source);
                owned.adopt(source, native.dispatch_release);
                owned.adopt(source, native.dispatch_source_cancel);
                return Stream.concat(
                    Stream.fromEffect(state),
                    Stream.mapEffect(posted, () => state),
                ).pipe(Stream.changes);
            }),
        );
        return { ...readers, state, changes };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(Layer.mergeAll(CoreFoundation.layer, DarwinNotification.layer, DarwinFfi.layer)));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Host };
