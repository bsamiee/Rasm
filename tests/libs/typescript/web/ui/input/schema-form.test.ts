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
        expectStatus: (name: string, text: string) => play.expect(HtmlLocator.role('status', { name })).toHaveText(text),
        expectValue: (name: string, value: string) => play.expect(field(name)).toHaveValue(value),
        expectInvalid: (name: string) => play.expect(field(name)).toHaveAttribute('aria-invalid', 'true'),
        respond: (settle: (waiting: Deferred.Deferred<(typeof Server)['stored'], RefusedError>) => Effect.Effect<unknown>) => Effect.andThen(Option.match(MutableRef.get(Server.answer), { onNone: () => Effect.die('nothing was sent'), onSome: settle }), TestHost.settle),
    };
});

const services = Layer.mergeAll(TestHost.layer(), AtomRegistry.layer, SaveOrder.layer);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps an error and a text with their row when one above goes, and offers no removal at the least count',
    Effect.fnUntraced(function* () {
        const { type, press, expectValue, expectInvalid, play } = yield* open('submit');
        yield* type('Code Lines 2', '');
        yield* expectInvalid('Code Lines 2');
        yield* press('Remove Lines 1');
        yield* expectValue('Code Lines 1', '');
        yield* expectInvalid('Code Lines 1');
        yield* play.expect(button('Remove Lines 1')).toBeAbsent();
    }, Effect.provide(services)),
);

it.effect(
    'calls a text typed back to the stored one saved, and sends the fields that differ alone',
    Effect.fnUntraced(function* () {
        const { type, press, expectStatus } = yield* open('submit');
        yield* type('Customer', 'Eve');
        yield* expectStatus('Status', 'edited');
        yield* type('Customer', 'Ada');
        yield* expectStatus('Status', 'saved');
        yield* type('City', 'Rome');
        yield* press('Save');
        assert.deepStrictEqual(
            MutableRef.get(Server.sent).map(({ changed }) => changed),
            [['address']],
        );
        yield* expectStatus('Status', 'saving');
    }, Effect.provide(services)),
);

it.effect(
    'puts a refusal on the row it was sent for after a row above it went, and says what no field shows',
    Effect.fnUntraced(function* () {
        const { type, press, expectStatus, expectInvalid, expectValue, respond, play } = yield* open('submit');
        yield* type('Code Lines 2', 'TAKEN');
        yield* press('Save');
        yield* press('Remove Lines 1');
        yield* respond(Deferred.fail(new RefusedError({ path: ['lines', 1, 'code'], message: 'Out of stock' })));
        yield* expectValue('Code Lines 1', 'TAKEN');
        yield* expectInvalid('Code Lines 1');
        yield* expectStatus('Status', 'failed');
        yield* play.expect(button('Lines · Out of stock')).toExist();
    }, Effect.provide(services)),
);

it.effect(
    'drops a refusal whose row is gone, also where a new row took its place',
    Effect.fnUntraced(function* () {
        const { type, press, expectStatus, respond } = yield* open('submit');
        yield* type('Code Lines 2', 'TAKEN');
        yield* press('Save');
        yield* press('Remove Lines 2');
        yield* press('Add');
        yield* type('Code Lines 2', 'NEW');
        yield* respond(Deferred.fail(new RefusedError({ path: ['lines', 1, 'code'], message: 'Out of stock' })));
        yield* expectStatus('Status', 'edited');
    }, Effect.provide(services)),
);

it.effect(
    'drops a refusal with the choice it was made for, and keeps the text of that choice',
    Effect.fnUntraced(function* () {
        const { type, press, expectStatus, expectValue, respond, play } = yield* open('submit');
        yield* press('Card');
        yield* type('Number', '4111');
        yield* press('Save');
        yield* respond(Deferred.fail(new RefusedError({ path: ['payment', 'number'], message: 'Declined' })));
        yield* expectStatus('Status', 'failed');
        yield* press('Cash');
        yield* expectStatus('Status', 'edited');
        yield* press('Card');
        yield* expectValue('Number', '4111');
        yield* play.expect(button('Payment · Declined')).toBeAbsent();
    }, Effect.provide(services)),
);

it.effect(
    'hands its draft to the page, which puts an earlier one back',
    Effect.fnUntraced(function* () {
        const { type, press, expectStatus, expectValue } = yield* open('submit');
        yield* type('Customer', 'Eve');
        yield* type('City', 'Rome');
        yield* press('Undo');
        yield* expectValue('Customer', 'Eve');
        yield* expectValue('City', 'Paris');
        yield* expectStatus('Status', 'edited');
    }, Effect.provide(services)),
);

it.effect(
    'takes a value that arrives into the fields nobody edited, inside a record too, and keeps the typing',
    Effect.fnUntraced(function* () {
        const { type, press, expectValue, expectStatus } = yield* open('submit');
        yield* type('City', 'Rome');
        yield* press('Load');
        yield* expectValue('Customer', 'Ada Lovelace');
        yield* expectValue('City', 'Rome');
        yield* expectValue('Street', 'Rue 1');
        yield* expectStatus('Status', 'edited');
    }, Effect.provide(services)),
);

it.effect(
    'saves by itself in a form that commits each field, sends what came during a save after it, and returns a refused one to the stored text',
    Effect.fnUntraced(function* () {
        const { press, respond, expectStatus, expectValue, play } = yield* open('field');
        yield* press('Remove Lines 1');
        yield* respond(Deferred.fail(new RefusedError({ path: ['lines'], message: 'Keep two' })));
        yield* expectValue('Code Lines 1', 'A');
        yield* expectValue('Code Lines 2', 'B');
        yield* expectStatus('Status', 'failed');
        yield* press('Remove Lines 1');
        yield* press('Add');
        assert.lengthOf(MutableRef.get(Server.sent), 2);
        yield* expectStatus('Status', 'saving');
        yield* respond(Deferred.fail(new RefusedError({ path: ['lines'], message: 'Keep two' })));
        yield* play.expect(button('Remove Lines 2')).toExist();
        yield* expectStatus('Status', 'failed');
    }, Effect.provide(services)),
);

it.effect(
    'shows every error once a wrong form is sent, sends nothing, and starts over on reset',
    Effect.fnUntraced(function* () {
        const { type, press, expectStatus, expectInvalid, expectValue } = yield* open('submit');
        yield* type('Customer', '');
        yield* press('Add');
        yield* press('Save');
        yield* expectInvalid('Customer');
        yield* expectInvalid('Code Lines 3');
        assert.lengthOf(MutableRef.get(Server.sent), 0);
        yield* expectStatus('Status', 'failed');
        yield* press('Reset');
        yield* expectValue('Customer', 'Ada');
        yield* expectStatus('Status', 'saved');
    }, Effect.provide(services)),
);
