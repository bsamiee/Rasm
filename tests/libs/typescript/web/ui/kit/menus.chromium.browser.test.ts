import { assert, expect, it } from '@effect/vitest';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { MenusCases } from '#/kit/menus.cases';

// --- [VALUES] --------------------------------------------------------------------------

const filter = page.getByRole('searchbox', { name: 'Filter' });

// --- [FIXTURES] ------------------------------------------------------------------------

const command = (name: string) => page.getByRole('menuitem', { name, exact: true });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'shows its commands for a tap with no keyboard over them, and filters once a composed word is written',
    Effect.fnUntraced(function* () {
        const { expectFocus, expectStatus } = yield* openCase(MenusCases.filter);
        yield* DeviceInput.touch(page.getByRole('button', { name: 'Edit' })).tap;
        yield* Effect.promise(() => expect.element(command('Paste')).toBeVisible());
        yield* nextFrame;
        assert.notStrictEqual(document.activeElement, filter.element());
        yield* DeviceInput.touch(filter).tap;
        yield* expectFocus(filter);
        const composition = DeviceInput.compose('pas');
        yield* composition.begin;
        yield* Effect.promise(() => expect.element(filter).toHaveValue('pas'));
        yield* nextFrame;
        yield* expectStatus('Query', '');
        yield* composition.end;
        yield* expectStatus('Query', 'pas');
        yield* Effect.promise(() => expect.element(command('Copy')).not.toBeInTheDocument());
        yield* Effect.promise(() => expect.element(command('Paste')).toBeVisible());
    }),
);
