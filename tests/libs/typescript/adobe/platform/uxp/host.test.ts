import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { UxpHost } from '@rasm/uxp/host';
import { Clock, Effect, Function, Schema } from 'effect';
import { vi } from 'vitest';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('UxpHost', (suite) => {
    suite.effect(
        'decodes the host module require resolves by name through the given schema, and refuses a name it resolves none for',
        Effect.fnUntraced(function* () {
            vi.stubGlobal('require', fakeRequire({ indesign: { app: { version: '21.2' } } }));
            const [loaded, refused] = yield* Effect.all([UxpHost.require('indesign', Schema.Struct({ app: Schema.Struct({ version: Schema.String }) })), Effect.flip(UxpHost.require('photoshop', Schema.String))]);
            assert.instanceOf(refused, ObjectModelError);
            assert.deepStrictEqual([loaded, refused.reason], [{ app: { version: '21.2' } }, { _tag: 'Refused' }]);
        }),
    );

    suite.effect(
        'reads nanoseconds where process.hrtime.bigint answers a number, as it does in UXP',
        Effect.fnUntraced(function* () {
            yield* fakeUxpRuntime();
            vi.spyOn(process.hrtime, 'bigint').mockReturnValue(Function.cast<number, bigint>(5));
            const [wall, first, second] = yield* Effect.all([Clock.currentTimeNanos, Clock.monotonicTimeNanos, Effect.delay(Clock.monotonicTimeNanos, '2 millis')]).pipe(Effect.provide(UxpHost.layer));
            assert.isBelow(Math.abs(Number(wall / 1_000_000n) - (yield* Clock.currentTimeMillis)), 5000);
            assert.isTrue(second - first >= 1_000_000n);
        }),
    );
});
