import { assert, it } from '@effect/vitest';
import { actWhenDrawn } from '@rasm/testing/web/act-when-drawn';
import { openCase } from '@rasm/testing/web/open-case';
import { pressWhileChanging } from '@rasm/testing/web/press-while-changing';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { RegistryCases } from '#/commands/registry.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([{ change: 'Rebind' }, { change: 'Offer' }, { change: 'Redraw' }])(
    'runs a command once for each press of its shortcut while a page answers $change',
    Effect.fnUntraced(function* ({ change }) {
        yield* openCase(RegistryCases.page);
        const missed = yield* pressWhileChanging({ key: { key: 'k', code: 'KeyK', altKey: true }, button: page.getByRole('button', { name: change }), runs: page.getByRole('status', { name: 'Runs' }), rounds: 6 });
        assert.deepStrictEqual(missed, []);
    }),
);

it.live(
    'hears a shortcut from the moment its command stands on the page, but not the one of a region nobody has used',
    Effect.fnUntraced(function* () {
        const { container, expectStatus } = yield* openCase(RegistryCases.page);
        const { answer } = yield* actWhenDrawn(
            () => container.querySelector('section'),
            () => {
                ['m', 'l'].forEach((key) => {
                    document.body.dispatchEvent(new KeyboardEvent('keydown', { key, code: `Key${key.toUpperCase()}`, altKey: true, bubbles: true, cancelable: true, composed: true }));
                });
            },
        );
        page.getByRole('button', { name: 'Open' })
            .element()
            .dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
        yield* answer;
        yield* Effect.sleep('300 millis');
        yield* expectStatus('Commands', 'lock');
    }),
);
