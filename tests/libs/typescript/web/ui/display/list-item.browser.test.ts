import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Effect } from 'effect';
import { page } from 'vitest/browser';
import { ListItemCases } from '#/display/list-item.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const getRow = (name: string) => page.getByRole('listitem').filter({ hasText: name }).element();

const getPartBox = (row: Element, name: string) => row.querySelector(`[part~='${name}']`)?.getBoundingClientRect() ?? new DOMRect();

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'names a control by its label alone, and reads its description and the reason it is off after the name',
    Effect.fnUntraced(function* () {
        yield* openCase(ListItemCases.ltr);
        const expectDescription = (role: 'link' | 'button' | 'menuitem', name: string, description: string) => Effect.promise(() => expect.element(page.getByRole(role, { name, exact: true })).toHaveAccessibleDescription(description));

        yield* expectDescription('button', 'Publish', 'Nothing changed since Monday');
        yield* expectDescription('link', 'Eli Wren', 'Last seen five months ago in a place with a long name');
        yield* Effect.promise(() => page.getByRole('button', { name: 'Actions' }).click());
        yield* expectDescription('menuitem', 'Copy address', '');
        yield* expectDescription('menuitem', 'Remove', 'For everyone on the team, Two people still use it');
    }),
);

it.effect(
    'hits a press anywhere on a row by its link, and one on a control in the row by that control',
    Effect.fnUntraced(function* () {
        yield* openCase(ListItemCases.ltr);
        const row = getRow('Eli Wren');
        const { left, top, width, height } = row.getBoundingClientRect();
        const invite = getPartBox(row, 'button');
        const points = Array.cartesian(
            Array.makeBy(19, (x) => left + (width * (x + 1)) / 20),
            Array.makeBy(5, (y) => top + (height * (y + 1)) / 6),
        );
        const hits = points.map(([x, y]) => ({ isInside: x > invite.left && x < invite.right && y > invite.top && y < invite.bottom, hit: document.elementFromPoint(x, y)?.closest('a, button')?.localName }));

        assert.deepStrictEqual(
            hits.filter(({ isInside }) => isInside).map(({ hit }) => hit),
            hits.filter(({ isInside }) => isInside).map(() => 'button'),
        );
        assert.deepStrictEqual(
            Array.dedupe(hits.filter(({ isInside }) => !isInside).map(({ hit }) => hit)).filter((hit) => hit !== 'button'),
            ['a'],
        );
    }),
);

it.effect.each(['ltr', 'rtl'] as const)(
    'keeps the sign, the words and the control of a row in reading order without a fault a reader meets, in %s',
    Effect.fnUntraced(function* (dir) {
        const { container } = yield* openCase(ListItemCases[dir]);
        const row = getRow('Eli Wren');
        const [sign, words, control] = ['leading', 'text', 'trailing'].map((name) => getPartBox(row, name));
        const ordered = dir === 'ltr' ? [sign, words, control] : [control, words, sign];

        assert.isTrue(ordered.every((box, index) => index === 0 || (ordered[index - 1]?.right ?? 0) <= (box?.left ?? 0)));
        const faults = yield* Effect.promise(() => scanAccessibility(container));
        assert.deepStrictEqual(
            faults.filter(({ outcome }) => outcome === 'violations'),
            [],
        );
    }),
);
