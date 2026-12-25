import '@rasm/web-motion/styles/motion.css';
import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { MotionToken } from '@rasm/web-motion/token';
import { Transition } from '@rasm/web-motion/transition';
import { Array, Duration, Effect, MutableRef, Option, Record } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import { vi } from 'vitest';
import { page, server, userEvent } from 'vitest/browser';
import { TextTransitionCases } from '#/text/transition.cases';

// --- [VALUES] --------------------------------------------------------------------------

const LAYER = '[data-moving-text]';

const LENGTH = Duration.toMillis('10 minutes');

const LIMIT = { chromium: 1, firefox: 1, webkit: 1.5 }[server.browser] ?? 1;

// --- [FIXTURES] ------------------------------------------------------------------------

type Glyph = { readonly text: string; readonly x: number; readonly y: number };

const glyphsOf = (root: Element, isHidden: (node: Node, at: number) => boolean): readonly Glyph[] => {
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    const texts = Array.unfold(walker.nextNode(), (text) => Option.map(Option.fromNullOr(text), (held) => [held, walker.nextNode()] as const));
    return texts.flatMap((text) =>
        [...new Intl.Segmenter().segment(text.textContent ?? '')].flatMap(({ segment, index }) => {
            const range = document.createRange();
            range.setStart(text, index);
            range.setEnd(text, index + segment.length);
            const { left, top, width, height } = range.getBoundingClientRect();
            const y = top + height / 2;
            return width === 0 || segment.trim() === '' || y < 0 || y > innerHeight || isHidden(text, index) ? [] : [{ text: segment, x: left + width / 2, y }];
        }),
    );
};

const restingOn = (status: HTMLElement) => glyphsOf(status, (node) => status.querySelector(LAYER)?.contains(node) === true);

const drawnOn = (status: HTMLElement): readonly Glyph[] => {
    const layer = status.querySelector(LAYER);
    const covered = [...(CSS.highlights.get('moving-text') ?? [])];
    const isCovered = (node: Node, at: number) =>
        covered.some(
            (range) => (range.startContainer === node ? at >= range.startOffset : node.compareDocumentPosition(range.startContainer) === Node.DOCUMENT_POSITION_PRECEDING) && (range.endContainer === node ? at < range.endOffset : node.compareDocumentPosition(range.endContainer) === Node.DOCUMENT_POSITION_FOLLOWING),
        );
    const pieces = [...(layer?.children ?? [])].filter((piece) => Number(getComputedStyle(piece).opacity) > 0.05);
    const moving = pieces.flatMap((piece) => {
        const wheel = piece.querySelector('[data-wheel]');
        const view = wheel ?? piece.firstElementChild ?? piece;
        const [, right = 0, , left = 0] = (/inset\((?<sides>[^\)]*)\)/v.exec(getComputedStyle(view).clipPath)?.groups?.['sides'] ?? '').split(' ').map((side) => Number.parseFloat(side));
        const box = view.getBoundingClientRect();
        const share = view instanceof HTMLElement ? box.width / view.offsetWidth : 1;
        return glyphsOf(view, () => false).filter(({ x, y }) => (wheel === null ? x > box.left + left * share && x < box.right - right * share : Math.abs(y - (box.top + box.height / 2)) < box.height / 2));
    });
    return [...glyphsOf(status, (node, at) => layer?.contains(node) === true || isCovered(node, at)), ...moving];
};

const straysOf = (drawn: readonly Glyph[], expected: readonly Glyph[]): readonly string[] => {
    const [extra, strays] = Array.mapAccum(expected, drawn, (rest, { text, x, y }) => {
        const distanceOf = (glyph: Glyph) => Math.hypot(glyph.x - x, glyph.y - y);
        const [near] = rest.filter((glyph) => glyph.text === text).toSorted((left, right) => distanceOf(left) - distanceOf(right));
        const found = near === undefined ? [`${text} is missing`] : [near].filter((glyph) => distanceOf(glyph) > LIMIT).map((glyph) => `${text} stands ${Math.round(glyph.x - x)}, ${Math.round(glyph.y - y)} px away`);
        return [rest.filter((glyph) => glyph !== near), found];
    });
    return [...strays.flat(), ...extra.map(({ text }) => `${text} is drawn once too often`)];
};

const open = Effect.fnUntraced(function* (state: (typeof TextTransitionCases)[keyof typeof TextTransitionCases]) {
    yield* Effect.promise(() => page.viewport(800, 600));
    yield* attachElement('style', { textContent: MotionScheme.make({ transitions: Record.map(MotionToken.scale, () => Transition.bezier(LENGTH, [0.4, 0, 0.6, 1])) }).toCss() });
    const container = yield* attachElement('main');
    yield* BrowserCase.mount(state, container);
    const status = page.getByRole('status').element();
    assert.instanceOf(status, HTMLElement);
    const clock = MutableRef.make(Number(document.timeline.currentTime));
    const now = vi.spyOn(AnimationTimeline.prototype, 'currentTime', 'get').mockReturnValue(MutableRef.get(clock));
    const next = Effect.andThen(
        Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Next' }))),
        Effect.promise(() => vi.waitUntil(() => status.getAnimations({ subtree: true }).some(({ playState }) => playState === 'running'))),
    );
    const at = (time: number) =>
        Effect.sync(() => {
            const begun = MutableRef.get(clock);
            now.mockReturnValue(MutableRef.setAndGet(clock, begun + time));
            status.getAnimations({ subtree: true }).forEach((animation) => {
                const elapsed = animation.startTime === null ? Number(animation.currentTime) + time : begun + time - Number(animation.startTime);
                animation.pause();
                Object.assign(animation, { currentTime: elapsed });
            });
        });
    return { status, next, at };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(Record.toEntries(TextTransitionCases).map(([name, state]) => ({ name, state })))(
    'draws $name first as it stood, goes on from where it is when it changes again, and ends as it stands',
    Effect.fnUntraced(function* ({ state }) {
        const { status, next, at } = yield* open(state);
        const stood = restingOn(status);
        yield* next;
        yield* at(0);
        const first = straysOf(drawnOn(status), stood);
        yield* at(LENGTH / 4);
        const half = drawnOn(status);
        yield* next;
        yield* at(0);
        const turned = straysOf(drawnOn(status), half);
        yield* at(LENGTH * 4);
        const last = straysOf(drawnOn(status), restingOn(status));

        assert.deepStrictEqual({ first, turned, last }, { first: [], turned: [], last: [] });
    }),
);

it.effect(
    'moves in a long text what the window shows',
    Effect.fnUntraced(function* () {
        const { status, next } = yield* open(TextTransitionCases.long);
        yield* next;
        const covered = [...(CSS.highlights.get('moving-text') ?? [])];
        const middle = (status.firstChild?.textContent ?? '').length / 2;

        assert.isNotEmpty(covered);
        assert.isTrue(covered.every(({ endOffset }) => endOffset < middle));
    }),
);

it.effect(
    'draws nothing for a text outside the window',
    Effect.fnUntraced(function* () {
        const { status } = yield* open(TextTransitionCases.label);
        status.style.setProperty('margin-block-start', '200vh');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Next' })));
        yield* Effect.promise(() => vi.waitUntil(() => status.textContent !== 'Copy link'));

        assert.strictEqual(status.innerHTML, 'Copied link');
    }),
);

it.effect(
    'leaves the plain text alone once it has arrived',
    Effect.fnUntraced(function* () {
        const { status, next } = yield* open(TextTransitionCases.label);
        yield* next;
        status.getAnimations({ subtree: true }).forEach((animation) => animation.finish());
        yield* Effect.promise(() => vi.waitUntil(() => status.querySelector(LAYER) === null));

        assert.strictEqual(status.innerHTML, 'Copied link');
        assert.strictEqual(CSS.highlights.get('moving-text')?.size, 0);
    }),
);

it.effect(
    'hides the text under its pieces',
    Effect.fnUntraced(function* () {
        const { status, next, at } = yield* open(TextTransitionCases.replaced);
        const colors = Effect.map(pixelsOf(status), (picture) => new Set(picture.sample(1).map(String)).size);
        const plain = yield* colors;
        yield* next;
        yield* at(LENGTH / 4);
        status.querySelector<HTMLElement>(LAYER)?.style.setProperty('visibility', 'hidden');

        assert.isAbove(plain, 8);
        assert.strictEqual(yield* colors, 1);
    }),
);

it.effect(
    'stands at once where it belongs under a selection, and moves again from there once nothing is selected',
    Effect.fnUntraced(function* () {
        const { status, next, at } = yield* open(TextTransitionCases.label);
        yield* next;
        getSelection()?.selectAllChildren(status);
        yield* Effect.promise(() => vi.waitUntil(() => status.querySelector(LAYER) === null));
        assert.strictEqual(getSelection()?.toString().trim(), 'Copied link');
        page.getByRole('button', { name: 'Next' })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true }));
        yield* Effect.promise(() => vi.waitUntil(() => status.textContent === 'Copy link'));
        assert.isNull(status.querySelector(LAYER));
        assert.strictEqual(CSS.highlights.get('moving-text')?.size, 0);
        getSelection()?.removeAllRanges();
        const stood = restingOn(status);
        yield* next;
        yield* at(0);

        assert.deepStrictEqual(straysOf(drawnOn(status), stood), []);
    }),
);

it.effect(
    'changes the plain text in a browser without highlights',
    Effect.fnUntraced(function* () {
        vi.stubGlobal('CSS', { supports: CSS.supports, escape: CSS.escape });
        const { status } = yield* open(TextTransitionCases.label);
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Next' })));
        yield* Effect.promise(() => vi.waitUntil(() => status.textContent !== 'Copy link'));

        assert.strictEqual(status.innerHTML, 'Copied link');
    }),
);

it.effect(
    'prints the text as it stands, in the middle of a movement too',
    Effect.fnUntraced(function* () {
        const { status, next, at } = yield* open(TextTransitionCases.label);
        yield* next;
        yield* at(LENGTH / 4);
        yield* emulateMedia({ media: 'print' });
        const printed = (yield* pixelsOf(status)).sample(1);
        status.querySelector(LAYER)?.remove();
        CSS.highlights.get('moving-text')?.clear();

        assert.deepStrictEqual(printed, (yield* pixelsOf(status)).sample(1));
    }),
);
