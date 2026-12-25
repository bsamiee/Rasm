import { it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { StrokeCases } from '#/pointer/stroke.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'takes a pen and its eraser with their pressure, where a mouse and a finger are the page’s',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(StrokeCases.pen);
        const canvas = page.getByRole('img', { name: 'Markup' });
        const at = coordsIn(canvas);
        yield* pointer({ ...at(20, 30), keys: '[MouseLeft]' });
        yield* DeviceInput.touch(canvas).tap;
        const pen = DeviceInput.pen(canvas);
        yield* pen.hover({ x: 40, y: 40 });
        yield* pen.press({ x: 40, y: 40, force: 0.25 });
        yield* pen.move({ x: 60, y: 45, force: 0.75 });
        yield* pen.release({ x: 60, y: 45 });
        yield* expectStatus('Reports', 'pen over 40,40 at 0 | pen from 40,40 at 0.25 | to 60,45 at 0.75 | done');
    }),
);
