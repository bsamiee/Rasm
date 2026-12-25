import { expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { MenuCases } from '#/actions/menu.cases';
import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';

// --- [FIXTURES] ------------------------------------------------------------------------

const row = (name: string) => page.getByRole('menuitem', { name, exact: true });

const middle = (name: string) => {
    const { left, top, width, height } = row(name).element().getBoundingClientRect();
    return { x: left + width / 2, y: top + height / 2 };
};

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'lays its actions around the press in the order of a clock, keeps the place of a gap, and picks by direction alone',
    Effect.fnUntraced(function* () {
        const { recordEvents, expectStatus } = yield* openCase(MenuCases.english);
        const area = page.getByText('Ring');
        const presses = yield* recordEvents('contextmenu');
        yield* Effect.promise(() => area.click({ button: 'right', position: { x: 420, y: 160 } }));
        yield* Effect.promise(() => expect.element(row('North')).toBeVisible());
        const [press] = presses();
        const findCenter = () => {
            const east = middle('East');
            const west = middle('West');
            return { x: (east.x + west.x) / 2, y: (east.y + west.y) / 2 };
        };
        yield* animationsOf(document.body).settle;
        yield* Effect.promise(() => expect.poll(() => Math.hypot(findCenter().x - (press?.clientX ?? 0), findCenter().y - (press?.clientY ?? 0))).toBeLessThan(3));
        const center = findCenter();
        const north = middle('North');
        const east = middle('East');

        expect(Math.abs(north.x - center.x)).toBeLessThan(2);
        expect(Math.abs(center.y - north.y - (east.x - center.x))).toBeLessThan(2);

        yield* Effect.promise(() => userEvent.pointer({ coords: { x: center.x + 160, y: center.y + 20 } }));
        yield* Effect.promise(() => expect.element(row('East')).toHaveAttribute('data-highlighted'));
        yield* Effect.promise(() => userEvent.pointer({ keys: '[MouseLeft]' }));
        yield* expectStatus('Done', 'East');
    }),
);
