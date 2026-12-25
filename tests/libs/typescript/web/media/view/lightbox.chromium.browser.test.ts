import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import '@rasm/web-media/view/picture.css';
import '@rasm/web-media/view/lightbox.css';
import { expect, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { LightboxCases } from '#/view/lightbox.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'turns to the next picture under a finger swept to the left, and closes under one swept down',
    Effect.fnUntraced(function* () {
        yield* openCase(LightboxCases.gallery);
        const picture = (name: string) => page.getByRole('img', { name }).first();
        yield* Effect.promise(() => expect.element(picture('Courtyard facade')).toBeVisible());
        yield* DeviceInput.touch(picture('Courtyard facade')).swipe({ x: -120, y: 0 });
        yield* Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent('2 of 3'));
        yield* DeviceInput.touch(picture('South elevation')).swipe({ x: 0, y: 120 });
        yield* Effect.promise(() => expect.element(page.getByRole('dialog')).not.toBeInTheDocument());
    }),
);
