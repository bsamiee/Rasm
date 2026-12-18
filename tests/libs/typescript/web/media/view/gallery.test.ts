import { it } from '@effect/vitest';
import { Gallery } from '@rasm/web-media/view/gallery';
import type { Picture } from '@rasm/web-media/view/picture';
import { Effect } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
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

it('gives gallery tiles keyboard-accessible names and opens the selected asset from click and keyboard input', async () => {
    const emitted = await Effect.gen(function* () {
        const play = yield* HtmlPlay.make(Gallery, { items, label: 'Project images', row: '160px', index: 0 });
        yield* play.expect(HtmlLocator.role('group', { name: 'Project images' })).toExist();
        const named = HtmlLocator.role('button', { name: 'Courtyard' });
        yield* play.expect(named).toHaveAttribute('tabindex', '0');
        yield* play.click(named);
        const other = HtmlLocator.role('button', { name: /2.*2/v });
        yield* play.focus(other);
        yield* play.keydown(other, 'Enter');
        return play.root.emitted;
    }).pipe(Effect.scoped, Effect.provide(TestHost.layer()), Effect.runPromise);

    expect(emitted).toStrictEqual([
        { _tag: 'Opened', index: 0 },
        { _tag: 'Opened', index: 1 },
    ]);
});
