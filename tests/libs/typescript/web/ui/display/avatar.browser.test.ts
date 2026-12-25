import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect } from 'effect';
import { page } from 'vitest/browser';
import { AvatarCases } from '#/display/avatar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'says each face of a row once, how many more there are, and a face beside its name not at all',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(AvatarCases.english);
        const labels = page
            .getByRole('img')
            .elements()
            .map((element) => element.ariaLabel);

        assert.deepStrictEqual(labels, ['Eli Wren', 'Online', 'علی رضایی', 'Noor', '148 more', 'Busy', 'Acme']);
        yield* Effect.promise(() => expect.element(page.getByRole('list', { name: 'Members' })).toBeVisible());
        const faults = yield* Effect.promise(() => scanAccessibility(container));
        assert.deepStrictEqual(
            faults.filter(({ outcome }) => outcome === 'violations'),
            [],
        );
    }),
);

it.effect(
    'writes counts and what is cut in the digits of the reader, and speaks the exact count',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(AvatarCases.persian);
        const badges = [...container.querySelectorAll('[part~="badge"]')].map((badge) => [...badge.children].map((child) => child.textContent));

        assert.deepStrictEqual(badges, [
            ['۹۹+', '1204 tasks'],
            ['۷', '7 notes'],
        ]);
        assert.deepStrictEqual(
            [...container.querySelectorAll('[part~="initials"]')].map((initials) => initials.textContent),
            ['EW', 'ع\u{200C}ر', 'N', '+۱۴۸', 'EW', 'A'],
        );
        yield* Effect.promise(() => expect.element(page.getByRole('img', { name: '۱۴۸ نفر دیگر' })).toBeVisible());
    }),
);

it.effect.each([{ state: 'english' }, { state: 'persian' }] as const)(
    'leaves the ground between two faces of a row in sight, in the $state case',
    Effect.fnUntraced(function* ({ state }) {
        const { container } = yield* openCase(AvatarCases[state], { style: 'background: rgb(0, 255, 0); zoom: 4' });
        const row = container.querySelector('[part~="avatars"]');
        assert(row !== null);
        const pixels = yield* pixelsOf(row);
        const middle = Math.floor(pixels.height / 2);
        const groundMask = Array.makeBy(Math.floor(pixels.width), (x) => pixels.at(x, middle)).map(([red, green, blue]) => green > 250 && red < 5 && blue < 5);
        const gapCount = groundMask.filter((green, x) => green && groundMask[x - 1] !== true).length;

        assert.isAtLeast(gapCount, 3);
        assert.isTrue(Array.makeBy(Math.floor(pixels.width), (x) => pixels.at(x, middle)).some(([red, green, blue]) => blue > 250 && red < 5 && green < 5));
    }),
);

it.effect(
    'leaves the initials clean where a picture fails, and covers them where it loaded',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(AvatarCases.english);
        const [loaded, failed, missing] = container.querySelectorAll('[part~="avatars"] [part~="portrait"]');
        assert(loaded !== undefined && failed !== undefined && missing !== undefined);
        const [loadedPixels, failedPixels] = yield* Effect.all([pixelsOf(loaded), pixelsOf(failed)]);
        const getColors = (pixels: typeof loadedPixels) => Array.dedupe(pixels.sample(2).map((pixel) => pixel.join()));

        assert.isTrue(loadedPixels.at(Math.floor(loadedPixels.width / 4), Math.floor(loadedPixels.height / 2)).join() === '0,0,255');
        assert.isAbove(getColors(failedPixels).length, 2);
    }),
);
