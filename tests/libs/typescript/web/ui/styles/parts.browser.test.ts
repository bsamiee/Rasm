import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Array, Effect } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = (attributes = '') => `<button class="part-button" ${attributes}>Go</button>`;

const members = {
    'three buttons': { markup: button() + button() + button(), gap: -1 },
    'three fills': { markup: button('data-variant="solid"').repeat(3), gap: 1 },
    'a popup behind the last': { markup: `${button()}${button()}${button()}<div popover>Menu</div>`, gap: -1 },
    'triggers in wrappers that attachMarkup no box': { markup: `${button()}<span style="display: contents">${button()}<div popover>Menu</div></span><span style="display: contents">${button()}<dialog>Card</dialog></span>`, gap: -1 },
    'a hidden native behind the last': { markup: `${button()}${button()}${button()}<select data-visually-hidden aria-label="Same"></select>`, gap: -1 },
    'links in a list': { markup: '<li><a class="part-button" href="#a">1</a></li><li><a class="part-button" href="#b">2</a></li><li><a class="part-button" href="#c">3</a></li>', gap: -1 },
} as const;

const attachMarkup = Effect.fnUntraced(function* (markup: string) {
    const main = yield* attachElement('main', { innerHTML: markup });
    return { main, findAll: (selector: string) => [...main.querySelectorAll<HTMLElement>(selector)] };
});

const getCornerRadii = (element: Element) => {
    const { borderTopLeftRadius, borderTopRightRadius, borderBottomRightRadius, borderBottomLeftRadius } = getComputedStyle(element);
    return [borderTopLeftRadius, borderTopRightRadius, borderBottomRightRadius, borderBottomLeftRadius].map(Number.parseFloat);
};

const isHit = (element: Element, x: number, y: number) => {
    const { left, top, width, height } = element.getBoundingClientRect();
    return document.elementFromPoint(left + width / 2 + x, top + height / 2 + y)?.closest('.part-button') === element;
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(Array.cartesian(Object.entries(members), Array.cartesian(['inline', 'block'] as const, ['ltr', 'rtl'] as const)).map(([[kind, { markup, gap }], [axis, dir]]) => ({ kind, markup, gap, axis, dir })))(
    'rounds the outer corners of $kind alone and leaves one line between two, along $axis in $dir',
    Effect.fnUntraced(function* ({ markup, gap, axis, dir }) {
        const { findAll } = yield* attachMarkup(`<div dir="${dir}" class="part-group" data-axis="${axis}">${markup}</div>${button()}`);
        const [first, second, third, single] = findAll('.part-button');
        assert(first !== undefined && second !== undefined && third !== undefined && single !== undefined);
        const [radius = 0] = getCornerRadii(single);
        const direction = axis === 'block' ? axis : dir;
        const startRadii = { block: [radius, radius, 0, 0], ltr: [radius, 0, 0, radius], rtl: [0, radius, radius, 0] }[direction];
        const one = first.getBoundingClientRect();
        const two = second.getBoundingClientRect();

        assert.deepStrictEqual([first, second, third].map(getCornerRadii), [startRadii, [0, 0, 0, 0], startRadii.map((corner) => radius - corner)]);
        assert.approximately({ block: two.top - one.bottom, ltr: two.left - one.right, rtl: one.left - two.right }[direction], gap, 0.02);
    }),
);

it.effect.each(Array.cartesian(['xs', 's', 'm', 'l'], ['compact', 'regular', 'comfortable']).map(([size, density]) => ({ size, density })))(
    'fits a button into a field as high as a lone button, and starts over in its popup, at $size and $density',
    Effect.fnUntraced(function* ({ size, density }) {
        const { main, findAll } = yield* attachMarkup(`<div data-size="${size}" data-density="${density}">${button()}<span class="part-inputGroup"><input aria-label="Amount">${button('popovertarget="more"')}<div popover id="more">${button()}</div></span></div>`);
        main.querySelector<HTMLElement>('[popover]')?.showPopover();
        const [single, nested, inside] = findAll('.part-button');
        const [field] = findAll('.part-inputGroup');
        assert(single !== undefined && nested !== undefined && inside !== undefined && field !== undefined);
        const [own, outer, inner, free] = [single, field, nested, inside].map((element) => element.getBoundingClientRect());
        const inset = ((outer?.height ?? 0) - (inner?.height ?? 0)) / 2;
        const [radius = 0] = getCornerRadii(single);

        [outer, free].forEach((box) => assert.approximately(box?.height ?? 0, own?.height ?? 1, 0.02));
        assert.isAtLeast(inset, 1);
        assert.approximately((outer?.right ?? 0) - (inner?.right ?? 0), inset, 0.02);
        getCornerRadii(nested).forEach((corner) => assert.approximately(corner, Math.max(0, radius - inset), 0.05));
        assert.deepStrictEqual(getCornerRadii(inside), getCornerRadii(single));
        main.querySelector<HTMLElement>('[popover]')?.hidePopover();
        assert.isTrue(isHit(nested, 0, 11) && isHit(nested, 0, -11));
    }),
);

it.effect(
    'grows what a finger hits and no box, and stops at a joined neighbor',
    Effect.fnUntraced(function* () {
        const { main, findAll } = yield* attachMarkup(`<div data-size="s" style="padding: 60px">${button()}<div style="block-size: 60px"></div><div class="part-group" data-axis="inline">${button()}${button()}</div></div>`);
        const [single, left, right] = findAll('button');
        assert(single !== undefined && left !== undefined && right !== undefined);
        const getBoxes = () =>
            findAll('button').map((element) => {
                const { left: x, top, width, height } = element.getBoundingClientRect();
                return { x, top, width, height };
            });
        const initialBoxes = getBoxes();
        const offset = single.offsetHeight / 2 + 2;
        const mouse = isHit(single, 0, offset);
        main.style.setProperty('--target-area', '44px');

        assert.deepStrictEqual({ mouse, finger: isHit(single, 0, offset), past: isHit(single, 0, 24), above: isHit(left, 0, -offset), over: isHit(left, left.offsetWidth / 2 + 2, 0), neighbor: isHit(right, 0, 0) }, { mouse: false, finger: true, past: false, above: true, over: false, neighbor: true });
        assert.deepStrictEqual(getBoxes(), initialBoxes);
    }),
);
