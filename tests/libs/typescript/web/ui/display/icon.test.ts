import { it } from '@effect/vitest';
import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Icon } from '@rasm/web-ui/display/icon';
import { HtmlLocator, HtmlScene } from 'effect/ui/html/testing';
import { Locator } from 'effect/ui/testing';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('references a sprite in its own view box and announces its label', () => {
    const scene = HtmlScene.start(Icon, { icon: SpriteSymbol.make({ id: 'sheet-mark', viewBox: [-2, 3, 40, 15] }), label: 'Sheet mark' });
    scene.expect(HtmlLocator.role('img', { name: 'Sheet mark' })).toHaveAttributes({ viewBox: '-2 3 40 15', 'aria-hidden': false });
    scene.expect(Locator.tag('use')).toHaveAttribute('href', '#sheet-mark');
});

it('marks unlabelled line art as directional and hides it from assistive technology', () => {
    const scene = HtmlScene.start(Icon, { icon: [['path', { d: 'M 1 3 L 8 9', 'stroke-width': 3 }]], directional: true });
    scene.expect(Locator.tag('svg')).toHaveAttributes({ 'aria-hidden': 'true', 'data-directional': '' });
    scene.expect(Locator.tag('path')).toHaveAttributes({ d: 'M 1 3 L 8 9', 'stroke-width': '3' });
    scene.expect(HtmlLocator.role('img')).toBeAbsent();
});

it('quotes a mask URL with a quote and backslash and exposes its label', () => {
    const scene = HtmlScene.start(Icon, { icon: Icon.Mask.make({ url: String.raw`/icons/pin"2\left.svg` }), label: 'Pinned' });
    const image = HtmlLocator.role('img', { name: 'Pinned' });
    scene.expect(image).toHaveAttribute('data-icon-mask', '');
    scene.expect(image).toHaveStyle({ '--icon-mask': String.raw`url("/icons/pin\22 2\5c left.svg")` });
});
