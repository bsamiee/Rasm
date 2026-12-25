import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import '@rasm/web-media/view/picture.css';
import '@rasm/web-media/view/comparison.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect, Record } from 'effect';
import { page } from 'vitest/browser';
import { ComparisonCases } from '#/view/comparison.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const teal = [0, 128, 128];

const orange = [255, 160, 0];

const comparison = page.getByRole('group', { name: 'Facade before and after' });

const divider = page.getByRole('slider', { name: 'Divider' });

const press = (name: string) => Effect.promise(() => page.getByRole('button', { name }).click());

const open = (state: Parameters<typeof openCase>[0], style = '') => openCase(state, { style: `inline-size: 400px; ${style}` }).pipe(Effect.tap(({ container }) => Effect.promise(() => expect.poll(() => container.querySelectorAll('[data-status="pending"]').length).toBe(0))));

const shown = (at: number) => Effect.map(pixelsOf(comparison.element()), (pixels) => pixels.at(at, 30));

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { direction: 'ltr', left: teal, right: orange, reads: 'Original 75% and Edited 25%', stepped: 'Original 74% and Edited 26%' },
    { direction: 'rtl', left: orange, right: teal, reads: 'Original 25% and Edited 75%', stepped: 'Original 26% and Edited 74%' },
])(
    'cuts both pictures where a drag leaves the divider, and steps it by key, $direction',
    Effect.fnUntraced(function* ({ direction, left, right, reads, stepped }) {
        const { container, keyboard, pointer, coordsIn } = yield* open(ComparisonCases.split, `direction: ${direction}`);
        const at = coordsIn(comparison);
        yield* pointer({ ...at(100, 60), keys: '[MouseLeft>]' }, at(200, 60));
        yield* Effect.promise(() => expect.element(comparison).toHaveAttribute('data-moving'));
        yield* pointer(at(300, 60));
        yield* Effect.promise(() => expect.element(divider).toHaveAttribute('aria-valuetext', reads));

        assert.isEmpty(container.getAnimations({ subtree: true }));
        assert.deepStrictEqual([yield* shown(280), yield* shown(320)], [left, right]);

        yield* pointer({ keys: '[/MouseLeft]' });
        yield* Effect.promise(() => expect.element(comparison).not.toHaveAttribute('data-dragging'));
        yield* keyboard('{ArrowLeft}');
        yield* Effect.promise(() => expect.element(divider).toHaveAttribute('aria-valuetext', stepped));
    }),
);

it.live(
    'takes the divider by its grip without moving it to the pointer',
    Effect.fnUntraced(function* () {
        const { pointer, coordsIn } = yield* open(ComparisonCases.split);
        const at = coordsIn(comparison);
        yield* pointer({ ...at(212, 100), keys: '[MouseLeft>]' }, at(252, 100), { keys: '[/MouseLeft]' });
        yield* Effect.promise(() => expect.element(divider).toHaveAttribute('aria-valuetext', 'Original 60% and Edited 40%'));
    }),
);

it.live(
    'glides to a side pressed by name, turns from where it is, and goes back when the name is pressed again',
    Effect.fnUntraced(function* () {
        const { container } = yield* open(ComparisonCases.split, '--motion-spatial: 3600s linear');
        const moving = animationsOf(container);
        const line = () => Math.round(divider.element().getBoundingClientRect().x);
        yield* press('Edited');
        yield* moving.seek({ progress: 0.3 });
        const midway = line();
        yield* press('Original');
        yield* moving.seek({ progress: 0 });

        assert.approximately(line(), midway, 1);

        yield* moving.finish;

        assert.deepStrictEqual([yield* shown(4), yield* shown(396)], [teal, teal]);

        yield* press('Original');
        yield* moving.finish;

        assert.deepStrictEqual([yield* shown(100), yield* shown(300)], [teal, orange]);
    }),
);

it.live(
    'lays one picture over the other as thickly as the slider says while blending',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* open(ComparisonCases.blend);
        divider.element().focus();
        yield* keyboard('{Shift>}{ArrowLeft>3/}{/Shift}');
        yield* animationsOf(container).finish;
        const mixed = yield* shown(200);

        Array.zipWith(mixed, [204, 154, 26], (drawn, computed) => assert.closeTo(drawn, computed, 2));
    }),
);

it.live(
    'exchanges the whole pictures in place at each press while blinking',
    Effect.fnUntraced(function* () {
        const { container, keyboard } = yield* open(ComparisonCases.blink);

        assert.deepStrictEqual([yield* shown(4), yield* shown(396)], [teal, teal]);

        yield* press('Edited');

        assert.isEmpty(container.getAnimations({ subtree: true }));
        assert.deepStrictEqual([yield* shown(4), yield* shown(396)], [orange, orange]);

        yield* keyboard(' ');

        assert.deepStrictEqual([yield* shown(4), yield* shown(396)], [teal, teal]);
    }),
);

it.live(
    'stacks both sides under their names when one fails, with its retry in reach',
    Effect.fnUntraced(function* () {
        yield* open(ComparisonCases.failed);
        yield* Effect.promise(() => expect.element(divider).not.toBeInTheDocument());
        const [first, second] = ['Original', 'Edited'].map((name) => page.getByRole('figure', { name }).element().getBoundingClientRect());

        assert.isAtMost(first?.bottom ?? Number.NaN, second?.top ?? Number.NaN);

        yield* press('Try again');
        yield* Effect.promise(() => expect.element(page.getByRole('button', { name: 'Try again' })).toBeVisible());
    }),
);

it.live(
    'prints both pictures whole, one below the other',
    Effect.fnUntraced(function* () {
        const { container } = yield* open(ComparisonCases.split);
        yield* emulateMedia({ media: 'print' });

        assert.deepStrictEqual(
            [...container.querySelectorAll('img')].map((image) => [image.width, image.height, getComputedStyle(image).clipPath]),
            [
                [400, 200, 'none'],
                [400, 267, 'none'],
            ],
        );
    }),
);

it.live.each(Record.toEntries(ComparisonCases))(
    'passes an accessibility scan, %s',
    Effect.fnUntraced(function* ([, state]) {
        const { container } = yield* open(state);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
