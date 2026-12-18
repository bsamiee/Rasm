import { it } from '@effect/vitest';
import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Icon } from '@rasm/web-ui/display/icon';
import { Effect } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'renders distinct icon forms including masks and directional indicators without announcing decorative art',
    Effect.fnUntraced(function* () {
        const symbol = yield* HtmlPlay.make(Icon, { icon: SpriteSymbol.make({ id: 'sheet-mark', viewBox: [-2, 3, 40, 15] }), label: 'Sheet mark' });
        yield* symbol.expect(HtmlLocator.role('img', { name: 'Sheet mark' })).toHaveAttributes({ viewBox: '-2 3 40 15', 'aria-hidden': false });
        yield* symbol.expect(Locator.tag('use')).toHaveAttribute('href', '#sheet-mark');
        const line = yield* HtmlPlay.make(Icon, { icon: [['path', { d: 'M 1 3 L 8 9', 'stroke-width': 3 }]], directional: true });
        yield* line.expect(Locator.tag('svg')).toHaveAttributes({ 'aria-hidden': 'true', 'data-directional': '', viewBox: '0 0 24 24', fill: 'none', stroke: 'currentColor' });
        yield* line.expect(Locator.tag('path')).toHaveAttributes({ d: 'M 1 3 L 8 9', 'stroke-width': '3' });
        yield* line.expect(HtmlLocator.role('img')).toBeAbsent();
        const mask = yield* HtmlPlay.make(Icon, { icon: Icon.Mask.make({ url: '/icons/pin.svg' }), label: 'Pinned' });
        yield* mask.expect(HtmlLocator.role('img', { name: 'Pinned' })).toHaveAttributes({ 'data-icon': '', 'data-icon-mask': '' });
    }, Effect.provide(TestHost.layer())),
);
