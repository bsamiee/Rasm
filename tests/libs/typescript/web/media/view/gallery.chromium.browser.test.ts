import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import '@rasm/web-media/view/gallery.css';
import '@rasm/web-media/view/picture.css';
import { expect, it } from '@effect/vitest';
import { holdRequests } from '@rasm/testing/web/hold-requests';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { GalleryCases } from '#/view/gallery.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'loads a tile that failed again by pointer and by key, and opens nothing',
    Effect.fnUntraced(function* () {
        const { answer, refuse } = yield* holdRequests('https://pictures.test');
        const { container, expectFocus, keyboard } = yield* openCase(GalleryCases.interrupted);
        const retry = page.getByRole('button', { name: 'Try again' });
        yield* refuse('purple');
        yield* Effect.promise(() => userEvent.click(retry));
        yield* refuse('purple');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Before' })));
        yield* Effect.promise(() => expect.element(retry).toBeVisible());
        yield* keyboard('{Tab}');
        yield* expectFocus(retry);
        yield* keyboard('{Enter}');
        yield* answer('purple', { type: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg" width="240" height="160"><rect width="240" height="160" fill="purple"/></svg>' });
        yield* Effect.promise(() => expect.poll(() => container.querySelector('img')?.naturalWidth).toBe(240));
        yield* Effect.promise(() => expect.element(page.getByRole('dialog')).not.toBeInTheDocument());
    }),
);
