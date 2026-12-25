import { assert, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Array, Effect, MutableRef } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { FocusFirstCases } from '#/focus/first.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { where: 'its first field, with none refused', state: FocusFirstCases.accepted, field: 'Title', found: [] },
    { where: 'a refused field in closed details', state: FocusFirstCases.scale, field: 'Scale', found: [] },
    { where: 'a refused field in details of a section hidden until found', state: FocusFirstCases.margin, field: 'Left margin', found: ['Margins'] },
])('puts focus on $where', ({ state, field, found }) =>
    Effect.gen(function* () {
        const { container, expectFocus } = yield* openCase(state);
        const opened = MutableRef.make<readonly (string | null)[]>([]);
        container.addEventListener('beforematch', ({ target }) => {
            MutableRef.update(opened, Array.appendAll(target instanceof HTMLElement && target.ariaLabel !== null ? [target.ariaLabel] : []));
        });
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Export' })));
        yield* expectFocus(page.getByRole('textbox', { name: field }));
        assert.deepStrictEqual(MutableRef.get(opened), found);
    }),
);
