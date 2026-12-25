import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import '@rasm/web-media/view/gallery.css';
import '@rasm/web-media/view/lightbox.css';
import '@rasm/web-media/view/picture.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Alt } from '@rasm/web-media/view/alt';
import { Gallery } from '@rasm/web-media/view/gallery';
import { Effect } from 'effect';
import { Ssr } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { page, userEvent } from 'vitest/browser';
import { GalleryCases } from '#/view/gallery.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const opener = (name: string) => page.getByRole('group', { name: 'Harbour library' }).getByRole('button', { name, exact: true });

const lightbox = page.getByRole('dialog', { name: 'Harbour library' });

const shows = (name: string) =>
    Effect.promise(async () => {
        await expect.element(lightbox.getByRole('img', { name, exact: true }).first()).toBeVisible();
        await expect.poll(() => lightbox.element().contains(document.activeElement)).toBe(true);
    });

const closes = () => Effect.promise(() => expect.element(lightbox).not.toBeInTheDocument());

const carried = () => Effect.promise(() => expect.poll(() => ['old', 'new'].map((side) => document.getAnimations().some(({ effect }) => effect instanceof KeyframeEffect && effect.pseudoElement === `::view-transition-${side}(media-harbour)`)), { timeout: 15_000 }).toStrictEqual([true, true]));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reaches every picture by arrow from one tab stop, and opens the one reached',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus } = yield* openCase(GalleryCases.album);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Before' })));
        yield* keyboard('{Tab}');
        yield* expectFocus(opener('Quay'));
        yield* keyboard('{Tab}');
        yield* expectFocus(page.getByRole('button', { name: 'After' }));
        yield* keyboard('{Shift>}{Tab}{/Shift}{ArrowRight}{ArrowDown}');
        yield* expectFocus(opener('Roof'));
        yield* keyboard('{Enter}');
        yield* shows('Roof');
    }),
);

it.live(
    'gives focus back to the picture last seen, not the one pressed',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus } = yield* openCase(GalleryCases.album);
        yield* Effect.promise(() => userEvent.click(opener('Section')));
        yield* shows('Section');
        yield* keyboard('{ArrowRight}');
        yield* shows('Reading room');
        yield* keyboard('{ArrowRight}');
        yield* shows('Stair');
        yield* keyboard('{Escape}');
        yield* closes();
        yield* expectFocus(opener('Stair'));
    }),
);

it.live(
    'carries the pressed picture into the lightbox, and the one last seen back to its place',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(GalleryCases.album);
        yield* Effect.all([carried(), Effect.promise(() => userEvent.click(opener('Reading room')))], { concurrency: 'unbounded' });
        yield* shows('Reading room');
        yield* Effect.promise(() => expect.poll(() => document.activeViewTransition ?? null).toBeNull());
        yield* Effect.all([carried(), keyboard('{Escape}')], { concurrency: 'unbounded' });
        yield* closes();
    }),
);

it.live(
    'steps to the next picture on the left in a right-to-left page',
    Effect.fnUntraced(function* () {
        const { keyboard } = yield* openCase(GalleryCases.mirrored);
        yield* Effect.promise(() => userEvent.click(opener('Section')));
        yield* shows('Section');
        yield* keyboard('{ArrowLeft}');
        yield* shows('Reading room');
    }),
);

it.live(
    'keeps the retry of a picture that failed apart from the button that opens it',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(GalleryCases.unavailable);
        const retry = page.getByRole('button', { name: 'Try again' });
        yield* Effect.promise(() => expect.element(retry).toBeVisible());
        yield* Effect.promise(() => userEvent.click(retry));
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
        yield* Effect.promise(() => expect.element(lightbox).not.toBeInTheDocument());
    }),
);

it.effect(
    'hydrates server-rendered tiles without replacing them',
    Effect.fnUntraced(function* () {
        const { adopted } = yield* Ssr.ssr(Gallery, { items: [{ image: { mime: 'image/jpeg', width: 240, height: 160 }, src: 'data:,', sources: [], alt: Alt.cases.Described.make({ text: 'Courtyard facade' }) }], label: 'Project images', rowHeight: '160px', index: 0, viewer: { popupId: 'harbour', open: false } });

        assert.include(adopted, '/Gallery');
    }, Effect.provide(TestHost.layer())),
);
