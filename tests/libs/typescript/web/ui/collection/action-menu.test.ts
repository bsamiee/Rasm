import { assert, it } from '@effect/vitest';
import { ActionMenu } from '@rasm/web-ui/collection/action-menu';
import { Effect, Schema } from 'effect';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const menuItems = [
    { value: 17, label: 'Duplicate', disabled: true },
    { value: 26, label: 'Rename', shortcut: 'R' },
    { value: 81, label: 'Archive', tone: 'danger' as const },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Menu = ActionMenu.of(Schema.Int);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'opens a named action menu with shortcuts and danger tone, marks disabled rows and emits the typed selected value',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Menu, { label: 'Actions', ariaLabel: 'Drawing actions', items: menuItems });
        const trigger = HtmlLocator.role('button', { name: 'Drawing actions' });
        yield* play.expect(Locator.attr('data-overlay-anchor')).toExist();
        yield* play.click(trigger);
        yield* play.expect(trigger).toHaveAttribute('aria-expanded', 'true');
        yield* play.expect(HtmlLocator.role('menuitem', { name: 'Duplicate' })).toHaveAttribute('aria-disabled', 'true');
        yield* play.expect(Locator.tag('kbd')).toHaveText('R');
        yield* play.expect(HtmlLocator.role('menuitem', { name: 'Archive' })).toHaveAttribute('data-tone', 'danger');
        yield* play.fire(HtmlLocator.role('menuitem', { name: 'Duplicate' }), 'click');
        assert.deepStrictEqual(play.root.emitted, []);
        yield* play.expect(trigger).toHaveAttribute('aria-expanded', 'true');
        yield* play.click(HtmlLocator.role('menuitem', { name: 'Archive' }));
        yield* play.expect(trigger).toHaveAttribute('aria-expanded', 'false');
        assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Picked', value: 81 }]);
    }, Effect.provide(TestHost.layer())),
);

it.effect(
    'disables the menu trigger when nothing can be chosen',
    Effect.fnUntraced(function* () {
        const play = yield* HtmlPlay.make(Menu, { label: 'Actions', items: [{ value: 17, label: 'Duplicate', disabled: true }] });
        yield* play.expect(HtmlLocator.role('button', { name: 'Actions' })).toBeDisabled();
        yield* play.expect(HtmlLocator.role('menu')).toBeAbsent();
    }, Effect.provide(TestHost.layer())),
);
