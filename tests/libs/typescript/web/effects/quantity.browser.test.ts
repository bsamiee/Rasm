import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { Quantity } from '@rasm/web-effects/quantity';
import { Effect, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const Amount = Schema.Finite.check(Schema.isBetween({ minimum: -500, maximum: 500 }));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop(
    'reads in script what a stylesheet computes, for any signal, range, unit and curve',
    { quantity: Schema.Struct({ from: Amount, to: Amount, start: Amount, length: Schema.Finite.check(Schema.isBetween({ minimum: 1, maximum: 500 })), curve: Schema.Literals(['linear', 'smooth', 'bell']), unit: Schema.Literals(['', 'px', 'deg', 's']) }), signal: Amount },
    Effect.fnUntraced(function* ({ quantity: { from, to, start, length, curve, unit }, signal }) {
        const node = yield* attachElement('div');
        const quantity = Quantity.make({ follows: '--signal', from, to, over: [start, start + length], curve, ...(unit !== '' && { unit }) });
        yield* attachElement('style', { textContent: '@property --computed { syntax: "<number>"; inherits: false; initial-value: 0; }' });
        node.style.cssText = `--signal: ${signal}${unit}; --computed: calc(${Quantity.toCss(quantity)})`;
        const style = getComputedStyle(node);
        assert.approximately(Quantity.read(quantity, style), Number(style.getPropertyValue('--computed')), 1e-2);
    }, Effect.scoped),
);

it.effect(
    'goes on past the ends of a signal it states no range for',
    Effect.fnUntraced(function* () {
        const node = yield* attachElement('div');
        node.style.cssText = '--pointer-x: 1.5';
        assert.strictEqual(Quantity.read({ follows: 'pointer-x', from: -10, to: 10 }, getComputedStyle(node)), 15);
    }, Effect.scoped),
);
