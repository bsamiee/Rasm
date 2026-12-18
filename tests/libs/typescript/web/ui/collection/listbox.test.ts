import { assert, it } from '@effect/vitest';
import { Listbox } from '@rasm/web-ui/collection/listbox';
import { Effect, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const listOptions = [
    { value: 7, label: 'Amber', disabled: true },
    { value: 15, label: 'Birch' },
    { value: 27, label: 'Beech', disabled: true },
    { value: 38, label: 'Cedar', description: 'Evergreen' },
    { value: 46, label: 'Chestnut' },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const List = Listbox.of(Schema.Int);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'skips disabled choices in both directions and activates the highlighted typed value',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(List, { label: 'Species', items: listOptions });
        const list = HtmlLocator.role('listbox', { name: 'Species' });
        yield* play.focus(list);
        yield* play.expect(HtmlLocator.role('option', { name: 'Birch' })).toHaveAttribute('aria-selected', 'true');
        yield* play.keydown(list, 'ArrowDown');
        const cedar = HtmlLocator.role('option', { name: 'Cedar' });
        yield* play.expect(cedar).toHaveAttributes({ 'aria-selected': 'true' });
        const selected = play.root.get(cedar);
        assert.isTrue(selected._tag === 'Element');
        const id = yield* Effect.fromNullishOr(selected.attrs?.['id']);
        const description = yield* Effect.fromNullishOr(selected.attrs?.['aria-describedby']);
        yield* play.expect(list).toHaveAttribute('aria-activedescendant', id);
        yield* play.expect(Locator.attr('id', description)).toHaveText('Evergreen');
        yield* play.keydown(list, 'ArrowUp');
        yield* play.keydown(list, 'Enter');
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Activated', value: 15 }]);
    }, Effect.provide(TestHost.layer())),
);

it.effect(
    'resolves multi-character typeahead and resets it on the test clock',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(List, { label: 'Species', items: listOptions });
        const list = HtmlLocator.role('listbox', { name: 'Species' });
        yield* play.focus(list);
        yield* play.keydown(list, 'c');
        yield* play.keydown(list, 'h');
        yield* play.expect(HtmlLocator.role('option', { name: 'Chestnut' })).toHaveAttribute('aria-selected', 'true');
        yield* TestClock.adjust('2 seconds');
        yield* play.keydown(list, 'b');
        yield* play.expect(HtmlLocator.role('option', { name: 'Birch' })).toHaveAttribute('aria-selected', 'true');
        yield* play.keydown(list, 'Enter');
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Activated', value: 15 }]);
    }, Effect.provide(TestHost.layer())),
);

it.effect(
    'leaves a fully disabled list without an active descendant or activation',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(List, { label: 'Species', items: [{ value: 7, label: 'Amber', disabled: true }] });
        const list = HtmlLocator.role('listbox', { name: 'Species' });
        yield* play.focus(list);
        yield* play.keydown(list, 'ArrowDown');
        yield* play.keydown(list, 'Enter');
        yield* play.expect(list).toHaveAttribute('aria-activedescendant', false);
        yield* play.expect(HtmlLocator.role('option', { name: 'Amber' })).toHaveAttributes({ 'aria-disabled': 'true', 'aria-selected': 'false' });
        assert.deepStrictEqual(play.root.emitted, []);
    }, Effect.provide(TestHost.layer())),
);
