import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import '@rasm/web-media/view/picture.css';
import '@rasm/web-media/view/lightbox.css';
import { assert, expect, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { holdRequests } from '@rasm/testing/web/hold-requests';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect, Fiber } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { LightboxCases } from '#/view/lightbox.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'turns to the next picture under a finger swept to the left, and closes under one swept down',
    Effect.fnUntraced(function* () {
        yield* openCase(LightboxCases.gallery);
        const picture = (name: string) => page.getByRole('img', { name }).first();
        yield* Effect.promise(() => expect.element(picture('Courtyard facade')).toBeVisible());
        yield* DeviceInput.touch(picture('Courtyard facade')).swipe({ x: -120, y: 0 });
        yield* Effect.promise(() => expect.element(page.getByText('2 of 3', { exact: true })).toBeVisible());
        yield* DeviceInput.touch(picture('South elevation')).swipe({ x: 0, y: 120 });
        yield* Effect.promise(() => expect.element(page.getByRole('dialog')).not.toBeInTheDocument());
    }),
);

it.live(
    'draws a thumbnail that failed with nothing to press inside it, and loads it again with its picture',
    Effect.fnUntraced(function* () {
        const { answer, refuse } = yield* holdRequests('https://pictures.test');
        const refusing = yield* Effect.forkScoped(Effect.forever(refuse('purple')));
        const { container } = yield* openCase(LightboxCases.interrupted);
        const thumbnail = page.getByRole('option', { name: 'Courtyard facade', exact: false });
        yield* Effect.promise(() => expect.element(thumbnail.getByTitle('Image failed to load')).toBeVisible());

        assert.isNull(thumbnail.element().querySelector('a, button'));
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);

        yield* Fiber.interrupt(refusing);
        yield* Effect.forkScoped(Effect.forever(answer('purple', { type: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg" width="240" height="160"><rect width="240" height="160" fill="purple"/></svg>' })));
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Try again' })));
        yield* Effect.promise(() => expect.poll(() => [...container.ownerDocument.querySelectorAll('img')].map(({ naturalWidth }) => naturalWidth)).toStrictEqual([240, 240, 240]));
    }),
);
