import { it } from '@effect/vitest';
import { Lightbox } from '@rasm/web-media/view/lightbox';
import type { Picture } from '@rasm/web-media/view/picture';
import { Effect } from 'effect';
import { HtmlLocator, HtmlPlay, HtmlScene } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';
import { expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const still = {
    image: { mime: 'image/jpeg', width: 1200, height: 800, dynamicRange: { _tag: 'High', transfer: 'pq' }, color: '#011c30' },
    src: '/full.jpg',
    sources: [
        { mime: 'image/webp', width: 400, src: '/small.webp' },
        { mime: 'image/jxl', width: 800, src: '/large.jxl' },
        { mime: 'image/jpeg', width: 400, src: '/small.jpg' },
    ],
    alt: { _tag: 'Described', text: 'Courtyard' },
} as const satisfies typeof Picture.Still.Type;
const items = [still, { ...still, src: '/detail.jpg', alt: { _tag: 'Decorative' } }] as const satisfies readonly [typeof Picture.Still.Type, typeof Picture.Still.Type];

// --- [COMPOSITION] ---------------------------------------------------------------------

it('emits a single Moved event when clicking an inactive lightbox filmstrip thumb', async () => {
    const emitted = await Effect.gen(function* () {
        const play = yield* HtmlPlay.make(Lightbox, { items, index: 0, open: true, label: 'Project details' });
        const secondThumb = HtmlLocator.role('option', { name: /2.*2/v });
        yield* play.click(secondThumb);
        return play.root.emitted;
    }).pipe(Effect.scoped, Effect.provide(TestHost.layer()), Effect.runPromise);

    expect(emitted).toStrictEqual([{ _tag: 'Moved', index: 1 }]);
});

it('disables navigation at lightbox endpoints and always points original-file action at the selected image', () => {
    const props = { items, index: 0, open: true, label: 'Project details' };
    const first = HtmlScene.start(Lightbox, props);
    first.expect(HtmlLocator.role('button', { name: 'Previous image' })).toBeDisabled();
    first.expect(HtmlLocator.role('button', { name: 'Next image' })).toBeDisabled(false);
    first.expect(HtmlLocator.role('link', { name: 'Open original' })).toHaveAttribute('href', '/full.jpg');
    const last = HtmlScene.start(Lightbox, { ...props, index: 1 });
    last.expect(HtmlLocator.role('button', { name: 'Next image' })).toBeDisabled();
    last.expect(HtmlLocator.role('button', { name: 'Previous image' })).toBeDisabled(false);
    last.expect(HtmlLocator.role('link', { name: 'Open original' })).toHaveAttribute('href', '/detail.jpg');

    expect(Locator.textOf(last.get(HtmlLocator.role('status')))).toMatch(/2.*2/v);
});
