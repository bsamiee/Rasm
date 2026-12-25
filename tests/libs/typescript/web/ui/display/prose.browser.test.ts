import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { ProseCases } from '#/display/prose.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'sets the headings of a document under the one of its page, and gives each an address of its own',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(ProseCases.page);
        const headings = page
            .getByRole('heading')
            .elements()
            .map(({ localName, id }) => [localName, id]);

        assert.deepStrictEqual(headings, [
            ['h1', ''],
            ['h2', 'foundations'],
            ['h3', 'loads-limits'],
            ['h3', 'loads-limits-2'],
            ['h5', 'بار-مجاز'],
        ]);
        yield* Effect.promise(() => page.getByRole('link', { name: 'بار مجاز' }).click());
        assert.strictEqual(container.querySelector(':target')?.id, 'بار-مجاز');
        location.hash = '';
    }),
);

it.effect(
    'names each task and each table for a reader, and lets keys scroll what is wider than the text',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(ProseCases.answer);
        yield* Effect.promise(() => expect.element(page.getByRole('checkbox', { name: 'Pile test' })).toBeChecked());
        yield* Effect.promise(() => expect.element(page.getByRole('checkbox', { name: 'Settlement' })).not.toBeChecked());
        const scrollers = [...container.querySelectorAll<HTMLElement>('.part-scroller')].map(({ localName, tabIndex, ariaLabel }) => ({ localName, tabIndex, ariaLabel }));

        assert.deepStrictEqual(scrollers, [
            { localName: 'div', tabIndex: 0, ariaLabel: 'Pile, Load' },
            { localName: 'pre', tabIndex: 0, ariaLabel: null },
        ]);
        assert.strictEqual(container.querySelector('h2')?.id, 'turn-3-foundations');
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);

it.effect(
    'keeps the addresses of headings apart that count by themselves, and names no table without titles',
    Effect.fnUntraced(function* () {
        const { container } = yield* openCase(ProseCases.untitled);

        assert.deepStrictEqual(
            [...container.querySelectorAll('h2')].map(({ id }) => id),
            ['step', 'step-2', 'step-2-2'],
        );
        assert.deepStrictEqual(
            [...container.querySelectorAll<HTMLElement>('.part-scroller')].map(({ role, tabIndex, ariaLabel }) => ({ role, tabIndex, ariaLabel })),
            [{ role: null, tabIndex: 0, ariaLabel: null }],
        );
        assert.deepStrictEqual(yield* Effect.promise(() => scanAccessibility(container)), []);
    }),
);
