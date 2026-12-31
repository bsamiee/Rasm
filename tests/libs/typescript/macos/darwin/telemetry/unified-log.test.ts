import { assert, layer, vi } from '@effect/vitest';
import { Ffi } from '@rasm/darwin/ffi';
import { sdk } from '@rasm/darwin/sdk';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { Context, Effect, Exit, Layer, Scope } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const { darwin_unified_log_privacy_private, darwin_unified_log_privacy_public } = sdk.enumerations.darwin_unified_log_privacy;

// --- [FIXTURES] ------------------------------------------------------------------------

const HANDLE = 27n;

const open = Effect.gen(function* () {
    const log = yield* UnifiedLog.layerNoDeps.pipe(Layer.fresh, Layer.build, Effect.map(Context.get(SystemLog)));
    return { log, write: yield* log.open('org.example.app') };
});

const listen = Effect.gen(function* () {
    const { functions } = yield* Ffi;
    const opened = vi.spyOn(functions, 'darwin_unified_log_open').mockReturnValue(HANDLE);
    const enabled = vi.spyOn(functions, 'darwin_unified_log_is_enabled').mockReturnValue(1);
    const writeSpy = vi.spyOn(functions, 'darwin_unified_log_write').mockReturnValue(1);
    const closed = vi.spyOn(functions, 'darwin_unified_log_close').mockReturnValue(undefined);
    const scope = yield* Scope.fork(yield* Effect.scope);
    return { ...(yield* Scope.provide(open, scope)), opened, enabled, writeSpy, closed, close: Scope.close(scope, Exit.void) };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Ffi.layer)('UnifiedLog', (suite) => {
    suite.effect(
        'keeps privacy local to each writer, even when both write to the same subsystem',
        Effect.fnUntraced(function* () {
            const { write, opened, writeSpy } = yield* listen;
            const published = yield* open.pipe(Effect.provideService(UnifiedLog.Privacy, 'public'));
            opened.mockReturnValueOnce(31n).mockReturnValueOnce(52n);
            published.write('topic', 'Warn', () => 'pässword');
            write('other', 'Fatal', () => 'pässword');
            assert.deepStrictEqual(opened.mock.calls, [
                ['org.example.app', 'topic'],
                ['org.example.app', 'other'],
            ]);
            assert.deepStrictEqual(writeSpy.mock.calls, [
                [31n, 0, 'pässword', darwin_unified_log_privacy_public],
                [52n, 0x11, 'pässword', darwin_unified_log_privacy_private],
            ]);
        }),
    );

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
            const { write, writeSpy } = yield* listen;
            write('topic', level, () => 'started');
            assert.deepStrictEqual(writeSpy.mock.calls, [[HANDLE, type, 'started', darwin_unified_log_privacy_private]]);
        }),
    );

    suite.effect(
        'writes no message at the thresholds `All` and `None`, between two it writes',
        Effect.fnUntraced(function* () {
            const { write, writeSpy } = yield* listen;
            (['Warn', 'All', 'None', 'Fatal'] as const).forEach((level) => write('topic', level, () => level));
            assert.deepStrictEqual(
                writeSpy.mock.calls.map((call) => call[2]),
                ['Warn', 'Fatal'],
            );
        }),
    );

    suite.effect(
        'leaves a message of a disabled type unevaluated',
        Effect.fnUntraced(function* () {
            const { write, enabled } = yield* listen;
            enabled.mockReturnValue(0);
            const message = vi.fn<() => string>();
            write('topic', 'Info', message);
            assert.deepStrictEqual(enabled.mock.calls, [[HANDLE, 0x01]]);
            assert.strictEqual(message.mock.calls.length, 0);
        }),
    );

    suite.effect(
        'refuses a subsystem holding a NUL',
        Effect.fnUntraced(function* () {
            const { log } = yield* listen;
            assert.strictEqual((yield* Effect.flip(log.open('org\0example'))).reason._tag, 'BadArgument');
        }),
    );

    suite.effect(
        'keeps one handle for each category, and replaces a NUL that would end a category or message early',
        Effect.fnUntraced(function* () {
            const { write, opened, writeSpy } = yield* listen;
            opened.mockReturnValueOnce(31n).mockReturnValueOnce(52n);
            ['topic', 'topic\0name', 'topic'].forEach((category) => write(category, 'Error', () => category));
            assert.deepStrictEqual(opened.mock.calls, [
                ['org.example.app', 'topic'],
                ['org.example.app', 'topic\uFFFDname'],
            ]);
            assert.deepStrictEqual(
                writeSpy.mock.calls.map(([handle, , message]) => [handle, message]),
                [
                    [31n, 'topic'],
                    [52n, 'topic\uFFFDname'],
                    [31n, 'topic'],
                ],
            );
        }),
    );

    suite.effect(
        'retries a failed open, formats only enabled messages and never replays a refused write',
        Effect.fnUntraced(function* () {
            const message = vi.fn<() => string>().mockReturnValue('ready');
            const { opened, enabled, writeSpy, closed, write, close } = yield* listen;
            opened.mockReturnValueOnce(0n);
            enabled.mockReturnValueOnce(0);
            writeSpy.mockReturnValueOnce(0);
            (['Warn', 'Debug', 'Info'] as const).forEach((level) => write('topic', level, message));
            yield* close;
            assert.deepStrictEqual(opened.mock.calls, [
                ['org.example.app', 'topic'],
                ['org.example.app', 'topic'],
            ]);
            assert.deepStrictEqual(enabled.mock.calls, [
                [HANDLE, 2],
                [HANDLE, 1],
            ]);
            assert.strictEqual(message.mock.calls.length, 1);
            assert.deepStrictEqual(writeSpy.mock.calls, [[HANDLE, 1, 'ready', darwin_unified_log_privacy_private]]);
            assert.deepStrictEqual(closed.mock.calls, [[HANDLE]]);
        }),
    );

    suite.effect(
        'skips a write if formatting the message closed its handle',
        Effect.fnUntraced(function* () {
            const { write, closed, writeSpy, close } = yield* listen;
            const run = Effect.runSyncWith(yield* Effect.context());
            write('topic', 'Info', () => {
                run(close);
                return 'closed';
            });
            assert.deepStrictEqual(closed.mock.calls, [[HANDLE]]);
            assert.deepStrictEqual(writeSpy.mock.calls, []);
        }),
    );

    suite.effect(
        'closes its handles with its scope and stops accepting writes through old handles',
        Effect.fnUntraced(function* () {
            const { log, write, writeSpy, closed, close } = yield* listen;
            write('topic', 'Error', () => 'recorded');
            assert.deepStrictEqual(closed.mock.calls, []);
            yield* close;
            write('topic', 'Error', () => 'after close');
            assert.deepStrictEqual(writeSpy.mock.calls, [[HANDLE, 0x10, 'recorded', darwin_unified_log_privacy_private]]);
            assert.deepStrictEqual(closed.mock.calls, [[HANDLE]]);
            assert.strictEqual((yield* Effect.flip(log.open('org.example.app'))).reason._tag, 'BadResource');
        }),
    );
});
