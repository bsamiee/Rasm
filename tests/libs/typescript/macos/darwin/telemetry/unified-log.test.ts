import { assert, layer, vi } from '@effect/vitest';
import { Ffi } from '@rasm/darwin/ffi';
import { sdk } from '@rasm/darwin/sdk';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { Context, Effect, Layer } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HANDLE = 27n;
const { darwin_unified_log_privacy_private } = sdk.enumerations.darwin_unified_log_privacy;

// --- [OPERATIONS] ----------------------------------------------------------------------

const listening = Effect.gen(function* () {
    const { functions } = yield* Ffi;
    const opened = vi.spyOn(functions, 'darwin_unified_log_open').mockReturnValue(HANDLE);
    const enabled = vi.spyOn(functions, 'darwin_unified_log_is_enabled').mockReturnValue(1);
    const written = vi.spyOn(functions, 'darwin_unified_log_write').mockReturnValue(1);
    const closed = vi.spyOn(functions, 'darwin_unified_log_close').mockReturnValue(undefined);
    return { log: Context.get(yield* UnifiedLog.pipe(Layer.fresh, Layer.build), SystemLog), opened, enabled, written, closed };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effect(Ffi, Ffi.make))('UnifiedLog', (suite) => {
    suite.effect.each([
        { level: 'Trace', type: 0x02 },
        { level: 'Debug', type: 0x02 },
        { level: 'Info', type: 0x01 },
        { level: 'Warn', type: 0x00 },
        { level: 'Error', type: 0x10 },
        { level: 'Fatal', type: 0x11 },
    ] as const)(
        'writes $level as the <os/log.h> type $type, private to the reader',
        Effect.fnUntraced(function* ({ level, type }) {
            const { log, written } = yield* listening;
            const write = yield* log.open('org.example.app');
            write('topic', level, () => 'started');
            assert.deepStrictEqual(written.mock.calls, [[HANDLE, type, 'started', darwin_unified_log_privacy_private]]);
        }),
    );

    suite.effect.each(['All', 'None'] as const)(
        'writes no message at the %s threshold',
        Effect.fnUntraced(function* (level) {
            const { log, written } = yield* listening;
            const write = yield* log.open('org.example.app');
            write('topic', level, () => 'started');
            assert.deepStrictEqual(written.mock.calls, []);
        }),
    );

    suite.effect(
        'leaves a message of a disabled type unevaluated',
        Effect.fnUntraced(function* () {
            const { log, enabled } = yield* listening;
            enabled.mockReturnValue(0);
            const message = vi.fn<() => string>(() => 'started');
            const write = yield* log.open('org.example.app');
            write('topic', 'Info', message);
            assert.deepStrictEqual(enabled.mock.calls, [[HANDLE, 0x01]]);
            assert.strictEqual(message.mock.calls.length, 0);
        }),
    );

    suite.effect(
        'replaces each NUL that would end a message early',
        Effect.fnUntraced(function* () {
            const { log, written } = yield* listening;
            const write = yield* log.open('org.example.app');
            write('topic', 'Error', () => 'alpha\0beta\0');
            assert.deepStrictEqual(
                written.mock.calls.map((call) => call[2]),
                ['alpha\uFFFDbeta\uFFFD'],
            );
        }),
    );

    suite.effect(
        'refuses a subsystem holding a NUL',
        Effect.fnUntraced(function* () {
            const { log } = yield* listening;
            assert.strictEqual((yield* Effect.flip(log.open('org\0example'))).reason._tag, 'BadArgument');
        }),
    );

    suite.effect(
        'routes each valid category through its own handle and rejects an embedded NUL',
        Effect.fnUntraced(function* () {
            const { log, opened, written } = yield* listening;
            opened.mockReturnValueOnce(31n).mockReturnValueOnce(52n);
            const write = yield* log.open('org.example.app');
            ['topic', 'topic\0name', 'other', 'topic'].forEach((category) => write(category, 'Error', () => category));
            assert.deepStrictEqual(opened.mock.calls, [
                ['org.example.app', 'topic'],
                ['org.example.app', 'other'],
            ]);
            assert.deepStrictEqual(
                written.mock.calls.map(([handle, , message]) => [handle, message]),
                [
                    [31n, 'topic'],
                    [52n, 'other'],
                    [31n, 'topic'],
                ],
            );
        }),
    );

    suite.effect(
        'closes its handles with its scope and stops accepting writes through old handles',
        Effect.fnUntraced(function* () {
            const { log, write, written, closed } = yield* Effect.gen(function* () {
                const held = yield* listening;
                const put = yield* held.log.open('org.example.app');
                put('topic', 'Error', () => 'recorded');
                assert.deepStrictEqual(held.closed.mock.calls, []);
                return { ...held, write: put };
            }).pipe(Effect.scoped);
            write('topic', 'Error', () => 'after close');
            assert.deepStrictEqual(written.mock.calls, [[HANDLE, 0x10, 'recorded', darwin_unified_log_privacy_private]]);
            assert.deepStrictEqual(closed.mock.calls, [[HANDLE]]);
            assert.strictEqual((yield* Effect.flip(log.open('org.example.app'))).reason._tag, 'BadResource');
        }),
    );
});
