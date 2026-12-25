import { assert, it } from '@effect/vitest';
import { Deferred, Effect, Layer, MutableRef, Option } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { HtmlLocator, HtmlPlay } from 'effect/ui/html/testing';
import { TestHost } from 'effect/ui/testing';
import { Page, RefusedError, SaveOrder, Server } from '#/input/schema-form.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const field = (name: string) => HtmlLocator.role('textbox', { name });

const button = (name: string) => HtmlLocator.role('button', { name });

const open = Effect.fnUntraced(function* (commit: 'submit' | 'field') {
    MutableRef.set(Server.sent, []);
    const play = yield* HtmlPlay.make(Page, { commit });
    return {
        play,
        type: Effect.fnUntraced(function* (name: string, value: string) {
            yield* play.focus(field(name));
            yield* play.type(field(name), value);
            yield* play.blur(field(name));
        }),
        press: (name: string) => play.click(button(name)),
        says: (name: string, text: string) => play.expect(HtmlLocator.role('status', { name })).toHaveText(text),
        holds: (name: string, value: string) => play.expect(field(name)).toHaveValue(value),
        wrong: (name: string) => play.expect(field(name)).toHaveAttribute('aria-invalid', 'true'),
        answer: (settle: (waiting: Deferred.Deferred<(typeof Server)['stored'], RefusedError>) => Effect.Effect<unknown>) => Effect.andThen(Option.match(MutableRef.get(Server.answer), { onNone: () => Effect.die('nothing was sent'), onSome: settle }), TestHost.settle),
    };
});

const services = Layer.mergeAll(TestHost.layer(), AtomRegistry.layer, SaveOrder.layer);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps an error and a text with their row when one above goes, and offers no removal at the least count',
    Effect.fnUntraced(function* () {
        const { type, press, holds, wrong, play } = yield* open('submit');
        yield* type('Code Lines 2', '');
        yield* wrong('Code Lines 2');
        yield* press('Remove Lines 1');
        yield* holds('Code Lines 1', '');
        yield* wrong('Code Lines 1');
        yield* play.expect(button('Remove Lines 1')).toBeAbsent();
    }, Effect.provide(services)),
);

it.effect(
    'calls a text typed back to the stored one saved, and sends the fields that differ alone',
    Effect.fnUntraced(function* () {
        const { type, press, says } = yield* open('submit');
        yield* type('Customer', 'Eve');
        yield* says('Status', 'edited');
        yield* type('Customer', 'Ada');
        yield* says('Status', 'saved');
        yield* type('City', 'Rome');
        yield* press('Save');
        assert.deepStrictEqual(
            MutableRef.get(Server.sent).map(({ changed }) => changed),
            [['address']],
        );
        yield* says('Status', 'saving');
    }, Effect.provide(services)),
);

it.effect(
    'puts a refusal on the row it was sent for after a row above it went, and says what no field shows',
    Effect.fnUntraced(function* () {
        const { type, press, says, wrong, holds, answer } = yield* open('submit');
        yield* type('Code Lines 2', 'TAKEN');
        yield* press('Save');
        yield* press('Remove Lines 1');
        yield* answer(Deferred.fail(new RefusedError({ path: ['lines', 1, 'code'], message: 'Out of stock' })));
        yield* holds('Code Lines 1', 'TAKEN');
        yield* wrong('Code Lines 1');
        yield* says('Status', 'refused');
    }, Effect.provide(services)),
);

it.effect(
    'takes a value that arrives into the fields nobody edited, inside a record too, and keeps the typing',
    Effect.fnUntraced(function* () {
        const { type, press, holds, says } = yield* open('submit');
        yield* type('City', 'Rome');
        yield* press('Load');
        yield* holds('Customer', 'Ada Lovelace');
        yield* holds('City', 'Rome');
        yield* holds('Street', 'Rue 1');
        yield* says('Status', 'edited');
    }, Effect.provide(services)),
);

it.effect(
    'saves by itself in a form that commits each field, sends what came during a save after it, and returns a refused one to the stored text',
    Effect.fnUntraced(function* () {
        const { press, answer, says, play } = yield* open('field');
        yield* press('Remove Lines 1');
        yield* press('Add');
        assert.lengthOf(MutableRef.get(Server.sent), 1);
        yield* says('Status', 'saving');
        yield* answer(Deferred.fail(new RefusedError({ path: ['lines'], message: 'Keep two' })));
        yield* play.expect(button('Remove Lines 2')).toExist();
        yield* says('Status', 'refused');
    }, Effect.provide(services)),
);

it.effect(
    'shows every error once a wrong form is sent, sends nothing, and starts over on reset',
    Effect.fnUntraced(function* () {
        const { type, press, says, wrong, holds } = yield* open('submit');
        yield* type('Customer', '');
        yield* press('Add');
        yield* press('Save');
        yield* wrong('Customer');
        yield* wrong('Code Lines 3');
        assert.lengthOf(MutableRef.get(Server.sent), 0);
        yield* says('Status', 'refused');
        yield* press('Reset');
        yield* holds('Customer', 'Ada');
        yield* says('Status', 'saved');
    }, Effect.provide(services)),
);
