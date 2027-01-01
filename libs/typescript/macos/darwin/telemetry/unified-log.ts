import { SystemLog } from '@rasm/telemetry/logs/system';
import { Context, Effect, Layer, type LogLevel, PlatformError } from 'effect';
import { Ffi } from '#/ffi';
import { sdk } from '#/sdk';

// --- [VALUES] --------------------------------------------------------------------------

const { OS_LOG_TYPE_DEBUG, OS_LOG_TYPE_INFO, OS_LOG_TYPE_DEFAULT, OS_LOG_TYPE_ERROR, OS_LOG_TYPE_FAULT } = sdk.constants;
const { darwin_unified_log_privacy } = sdk.enumerations;
const PRIVACY = {
    private: darwin_unified_log_privacy.darwin_unified_log_privacy_private,
    public: darwin_unified_log_privacy.darwin_unified_log_privacy_public,
    privateHash: darwin_unified_log_privacy.darwin_unified_log_privacy_private_hash,
    sensitive: darwin_unified_log_privacy.darwin_unified_log_privacy_sensitive,
    sensitiveHash: darwin_unified_log_privacy.darwin_unified_log_privacy_sensitive_hash,
};
const LOG_TYPES = { Trace: OS_LOG_TYPE_DEBUG, Debug: OS_LOG_TYPE_DEBUG, Info: OS_LOG_TYPE_INFO, Warn: OS_LOG_TYPE_DEFAULT, Error: OS_LOG_TYPE_ERROR, Fatal: OS_LOG_TYPE_FAULT, All: undefined, None: undefined } satisfies Record<LogLevel.LogLevel, number | undefined>;

// --- [TYPES] ---------------------------------------------------------------------------

const Privacy = Context.Reference<keyof typeof PRIVACY>('@rasm/darwin/telemetry/unified-log/Privacy', { defaultValue: () => 'private' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const toText = (text: string) => text.replaceAll('\0', '\uFFFD');

// --- [COMPOSITION] ---------------------------------------------------------------------

const make = Effect.gen(function* () {
    const [{ functions }, handles, privacy] = yield* Effect.all([Ffi, Ffi.scopedStack, Effect.map(Privacy, (mode) => PRIVACY[mode])]);
    const subsystems = new Map<string, Map<string, bigint>>();
    const write = (handle: bigint, type: number, text: string) => !handles.disposed && functions.darwin_unified_log_write(handle, type, toText(text), privacy);
    return {
        open: Effect.fnUntraced(function* (subsystem: string) {
            yield* subsystem.includes('\0') ? Effect.fail(PlatformError.badArgument({ module: SystemLog.key, method: 'open', description: 'subsystem contains NUL byte' })) : Effect.void;
            yield* handles.disposed ? Effect.fail(PlatformError.systemError({ _tag: 'BadResource', module: SystemLog.key, method: 'open', pathOrDescriptor: subsystem, description: 'unified log closed' })) : Effect.void;
            const logs = subsystems.getOrInsertComputed(subsystem, () => new Map<string, bigint>());
            const openCategory = (category: string) => {
                const handle = functions.darwin_unified_log_open(subsystem, category);
                return handle === 0n ? handle : logs.getOrInsert(category, handles.adopt(handle, functions.darwin_unified_log_close));
            };
            return (category: string, severity: LogLevel.LogLevel, message: () => string) => {
                const type = handles.disposed ? undefined : LOG_TYPES[severity];
                const name = toText(category);
                const handle = type === undefined ? 0n : (logs.get(name) ?? openCategory(name));
                return type !== undefined && handle !== 0n && functions.darwin_unified_log_is_enabled(handle, type) !== 0 && write(handle, type, message());
            };
        }),
    };
});

const layerNoDeps = Layer.effect(SystemLog, make);
const UnifiedLog = { Privacy, layerNoDeps, layer: layerNoDeps.pipe(Layer.provide(Ffi.layer)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
