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
        'opens no handle for a category holding a NUL',
        Effect.fnUntraced(function* () {
            const { log, opened } = yield* listening;
            const write = yield* log.open('org.example.app');
            write('topic\0name', 'Error', () => 'started');
            assert.deepStrictEqual(opened.mock.calls, []);
        }),
    );

    suite.effect(
        'opens one handle per category',
        Effect.fnUntraced(function* () {
            const { log, opened } = yield* listening;
            const write = yield* log.open('org.example.app');
            ['topic', 'other', 'topic'].forEach((category) => write(category, 'Error', () => 'started'));
            assert.deepStrictEqual(opened.mock.calls, [
                ['org.example.app', 'topic'],
                ['org.example.app', 'other'],
            ]);
        }),
    );

    suite.effect(
        'closes its handles with its scope',
        Effect.fnUntraced(function* () {
            const { closed } = yield* listening.pipe(
                Effect.tap(({ log }) => Effect.map(log.open('org.example.app'), (write) => write('topic', 'Error', () => 'started'))),
                Effect.scoped,
            );
            assert.deepStrictEqual(closed.mock.calls, [[HANDLE]]);
        }),
    );

    suite.effect(
        'refuses to open or write once its scope has closed',
        Effect.fnUntraced(function* () {
            const { log, put, written } = yield* listening.pipe(
                Effect.flatMap((held) => Effect.map(held.log.open('org.example.app'), (write) => ({ ...held, put: write }))),
                Effect.scoped,
            );
            put('topic', 'Error', () => 'started');
            assert.deepStrictEqual(written.mock.calls, []);
            assert.strictEqual((yield* Effect.flip(log.open('org.example.app'))).reason._tag, 'BadResource');
        }),
    );
});
