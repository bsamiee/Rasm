import { it } from '@effect/vitest';
import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Icon } from '@rasm/web-ui/display/icon';
import { Effect } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'references a sprite symbol in the box it was drawn in and announces its label',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Icon, { icon: SpriteSymbol.make({ id: 'sheet-mark', viewBox: [-2, 3, 40, 15] }), label: 'Sheet mark' });
        yield* play.expect(HtmlLocator.role('img', { name: 'Sheet mark' })).toHaveAttributes({ viewBox: '-2 3 40 15', 'aria-hidden': false });
        yield* play.expect(Locator.tag('use')).toHaveAttribute('href', '#sheet-mark');
    }, Effect.provide(TestHost.layer())),
);

it.effect(
    'draws unlabelled line art directional and hides it from assistive technology',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Icon, { icon: [['path', { d: 'M 1 3 L 8 9', 'stroke-width': 3 }]], directional: true });
        yield* play.expect(Locator.tag('svg')).toHaveAttributes({ 'aria-hidden': 'true', 'data-directional': '' });
        yield* play.expect(Locator.tag('path')).toHaveAttributes({ d: 'M 1 3 L 8 9', 'stroke-width': '3' });
        yield* play.expect(HtmlLocator.role('img')).toBeAbsent();
    }, Effect.provide(TestHost.layer())),
);

it.effect(
    'announces a masked image by its label',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Icon, { icon: Icon.Mask.make({ url: '/icons/pin.svg' }), label: 'Pinned' });
        yield* play.expect(HtmlLocator.role('img', { name: 'Pinned' })).toHaveAttribute('data-icon-mask', '');
    }, Effect.provide(TestHost.layer())),
);
