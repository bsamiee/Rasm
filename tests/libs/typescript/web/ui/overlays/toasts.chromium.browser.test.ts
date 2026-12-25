import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { countLayouts } from '@rasm/testing/web/count-layouts';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { ToastsCases } from '#/overlays/toasts.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const frontToast = page.getByRole('dialog', { name: 'Sheet renamed' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'opens its stack without a layout per frame',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn } = yield* openCase(ToastsCases.stacked);
        yield* Effect.promise(() => expect.element(frontToast).toBeVisible());
        yield* Effect.sleep('600 millis');
        yield* pointer(coordsIn(frontToast)(20, 10));
        yield* Effect.promise(() => expect.poll(() => document.querySelector(`[part~='Toasts'][data-expanded]`)).not.toBeNull());
        assert.isNotEmpty(document.querySelector(`[part~='ToastProvider-viewport']`)?.getAnimations({ subtree: true }) ?? []);
        assert.isAtMost(yield* countLayouts(Effect.sleep('200 millis')), 2);
    }),
);

it.live(
    'leaves under a finger that starts beside its text',
    Effect.fnUntraced(function* () {
        yield* openCase(ToastsCases.page);
        yield* Effect.promise(() => page.getByRole('button', { name: 'remove' }).click());
        const toast = page.getByRole('dialog', { name: 'Sheet removed' });
        yield* Effect.promise(() => expect.element(toast).toBeVisible());
        yield* Effect.sleep('600 millis');
        yield* DeviceInput.touch(toast).swipe({ x: 0, y: 90 });
        yield* Effect.promise(() => expect.element(page.getByRole('status')).toHaveTextContent('swipe'));
    }),
);

it.live(
    'fades without travel where motion is reduced',
    Effect.fnUntraced(function* () {
        yield* emulateMedia({ reducedMotion: 'reduce' });
        yield* openCase(ToastsCases.page);
        yield* Effect.promise(() => page.getByRole('button', { name: 'rename' }).click());
        yield* Effect.promise(() => expect.element(frontToast).toBeInTheDocument());
        yield* Effect.promise(() => expect.poll(() => Object.hasOwn(frontToast.element().dataset, 'startingStyle')).toBe(false));
        const { bottom } = frontToast.element().getBoundingClientRect();
        yield* animationsOf(document.body).finish;
        assert.closeTo(frontToast.element().getBoundingClientRect().bottom, bottom, 0.5);
    }),
);
