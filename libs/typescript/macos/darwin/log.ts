import { Buffer } from 'node:buffer';
import { Array, Context, Effect, Layer, type LogLevel, Option } from 'effect';
import { DarwinError, DarwinFfi } from '#/ffi';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OS_LOG = { types: { default: 0x00, info: 0x01, debug: 0x02, error: 0x10, fault: 0x11 }, header: Uint8Array.of(0x02, 0x01, 0x22, 0x08), format: '\0%{public}s\0' } as const;
const LOG_TYPES = { Trace: 'debug', Debug: 'debug', Info: 'info', Warn: 'error', Error: 'error', Fatal: 'fault' } as const satisfies Record<LogLevel.Severity, keyof typeof OS_LOG.types>;

// --- [SERVICES] ------------------------------------------------------------------------

class UnifiedLog extends Context.Service<UnifiedLog>()('@rasm/darwin/log/UnifiedLog', {
    make: Effect.gen(function* () {
        const { ffi, native, encoder } = yield* DarwinFfi;
        const { _dyld_image_count: imageCount, _dyld_get_image_header: imageHeader, _os_log_impl: logWrite } = native;
        const handles = new Set<bigint>();
        const caches: Map<string, bigint>[] = [];
        let closed = false;
        yield* Effect.addFinalizer(() =>
            Effect.sync(() => {
                closed = true;
                for (const cache of caches) {
                    cache.clear();
                }
                caches.length = 0;
                for (const handle of handles) {
                    native.os_release(handle);
                }
                handles.clear();
            }),
        );
        const open = (subsystem: string) =>
            Effect.suspend(() => {
                const [length, literal] = [new BigUint64Array(1), Buffer.from(OS_LOG.format)];
                return Array.findFirst(Array.makeBy(imageCount(), imageHeader), (header) => {
                    const section = header === 0n ? 0n : native.getsectiondata(header, '__TEXT', '__oslogstring', length);
                    const size = Number(length[0] ?? 0n);
                    const at = section === 0n || size <= 0 ? -1 : ffi.toBuffer(section, size, false).indexOf(literal);
                    return at < 0 ? Option.none() : Option.some({ dso: header, format: section + BigInt(at + 1) });
                }).pipe(Effect.fromOption(DarwinError.of({ _tag: 'Unavailable' }, '__oslogstring %{public}s')));
            }).pipe(
                Effect.map(({ dso, format }) => {
                    const categories = new Map<string, bigint>();
                    caches.push(categories);
                    const argument = Buffer.alloc(OS_LOG.header.length + BigUint64Array.BYTES_PER_ELEMENT);
                    argument.set(OS_LOG.header);
                    const pinned = new Set<Uint8Array>();
                    return (category: string, severity: LogLevel.Severity, message: () => string) => {
                        if (closed) {
                            return;
                        }
                        const log = categories.getOrInsertComputed(category, (named) => {
                            const created = native.os_log_create(subsystem, named);
                            if (created !== 0n) {
                                handles.add(created);
                            }
                            return created;
                        });
                        const type = OS_LOG.types[LOG_TYPES[severity]];
                        if (log === 0n || native.os_log_type_enabled(log, type) === 0) {
                            return;
                        }
                        const payload = encoder.encode(`${message()}\0`);
                        pinned.add(payload);
                        try {
                            argument.writeBigUInt64LE(ffi.getRawPointer(payload), OS_LOG.header.length);
                            logWrite(dso, log, type, format, argument, argument.length);
                        } finally {
                            pinned.delete(payload);
                        }
                    };
                }),
            );
        return { open };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide(DarwinFfi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnifiedLog };
