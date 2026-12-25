import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { Paint } from '@rasm/web-effects/paint';
import { PaintLayer } from '@rasm/web-effects/paint-layer';
import { Array, Effect, Order } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { PaintLayerCases } from '#/paint-layer.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'softens what lies behind it more and more toward one side',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: ':root { --color-neutral-text: rgb(0 0 0); --color-canvas: rgb(255 255 255); }' });
        const { container } = yield* openCase(PaintLayerCases.softeningEdge, { style: 'inline-size: 320px' });
        const { at } = yield* pixelsOf(container);
        const contrast = (y: number) => {
            const row = Array.makeBy(200, (step) => at(60 + step, y)[0]);
            return Array.max(row, Order.Number) - Array.min(row, Order.Number);
        };
        assert.isAbove(contrast(4), 240);
        assert.isBelow(contrast(230), 40);
    }, Effect.scoped),
);

it.live.each([
    { name: 'half clear', layer: { opacity: 0.5 }, blurred: 160, corner: 160 },
    { name: 'blended with the page', layer: { blend: 'multiply', paint: [Paint.Solid({ color: 'canvas' })] }, blurred: 40, corner: 40 },
    { name: 'cut to a disc', layer: { mask: [Paint.Radial({ center: { x: 0.5, y: 0.5 }, radius: { pixels: 80 }, stops: [{ color: 'canvas' }, { color: 'canvas', position: 0.9 }, { color: 'canvas', alpha: 0 }] })] }, blurred: 40, corner: 255 },
] satisfies readonly { readonly name: string; readonly layer: Parameters<typeof PaintLayer.make>[0]; readonly blurred: number; readonly corner: number }[])(
    'keeps the blur of a layer that is $name',
    Effect.fnUntraced(function* ({ layer, blurred, corner }) {
        yield* attachElement('style', { textContent: ':root { --color-canvas: rgb(255 255 255); } section { background: repeating-linear-gradient(90deg, #000 0 8px, #fff 8px 16px); }' });
        const page = yield* attachElement('main');
        page.style.inlineSize = '320px';
        yield* BrowserHost.mountEffect(PaintLayerCases.solid.component, { layers: [PaintLayer.make({ backdrop: { blur: 16 }, stack: 'over', ...layer })], text: '', radius: 0 }, page, { head: false });
        const { at } = yield* pixelsOf(page);
        const contrast = (from: number, y: number) => {
            const row = Array.makeBy(32, (step) => at(from + step, y)[0]);
            return Array.max(row, Order.Number) - Array.min(row, Order.Number);
        };
        assert.isAtMost(contrast(144, 128), blurred);
        assert.approximately(contrast(4, 8), corner, corner === 255 ? 1 : corner);
    }, Effect.scoped),
);
