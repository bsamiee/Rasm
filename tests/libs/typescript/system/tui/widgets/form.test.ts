import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertTrue } from '@effect/vitest/utils';
import { TuiHarness } from '@rasm/tui/harness';
import { Form } from '@rasm/tui/widgets/form';
import { Effect, Formatter, Option, Predicate, Redacted, Schema } from 'effect';
import { Locator } from 'effect/ui/testing';

// --- [CONSTANTS] -----------------------------------------------------------------------

const stage = { width: 100, height: 24, depth: 24 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const field = (placeholder: string) =>
    Locator.make(`input ${placeholder}`, (root) =>
        Locator.tag('input')
            .all(root)
            .filter((node) => node.props?.['placeholder'] === placeholder),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const EditorForm = Form.make({ quantity: { label: 'Quantity', placeholder: 'Units', required: 'Quantity is required', schema: Schema.FiniteFromString }, token: { label: 'Token', placeholder: 'Access token', required: 'Token is required', secret: true }, note: { label: 'Note', placeholder: 'Optional note' } });

// --- [TESTS] ---------------------------------------------------------------------------

describe('@rasm/tui Form', () => {
    it.effect(
        'rejects missing required input, focuses the invalid field, and emits decoded and redacted values when submitted',
        Effect.fnUntraced(function* () {
            const { root, press, type } = yield* TuiHarness.play(EditorForm, { submit: 'Apply settings' }, stage);
            yield* root.expect(field('Units')).toBeFocused();
            yield* root.click('Apply settings');
            yield* root.expect(Locator.text('Quantity is required')).toExist();
            yield* root.expect(field('Units')).toBeFocused();
            assert.deepStrictEqual(root.root.emitted, []);
            yield* type('17');
            yield* press('tab');
            yield* root.expect(field('Access token')).toBeFocused();
            yield* type('private-key');
            yield* root.click('Apply settings');
            const [submitted] = root.root.emitted;
            assert.strictEqual(root.root.emitted.length, 1);
            assertDefined(submitted);
            assertTrue(Predicate.isTagged(submitted, 'Submitted'));
            assert.strictEqual(submitted.values.quantity, 17);
            assert.strictEqual(Redacted.value(submitted.values.token), 'private-key');
            assert.deepStrictEqual(submitted.values.note, Option.none());
            assert.strictEqual(Formatter.formatJson(submitted.values.token), '"<redacted>"');
        }),
    );

    it.effect(
        'does not emit when the required field cannot be decoded, even with every required field filled',
        Effect.fnUntraced(function* () {
            const { root } = yield* TuiHarness.play(EditorForm, { submit: 'Apply settings', initial: { quantity: 'not a number', token: 'supplied' } }, stage);
            yield* root.click('Apply settings');
            assert.deepStrictEqual(root.root.emitted, []);
            yield* root.expect(field('Units')).toBeFocused();
        }),
    );

    it.effect(
        'cancels without emitting form values',
        Effect.fnUntraced(function* () {
            const { root, press } = yield* TuiHarness.play(EditorForm, { submit: 'Apply settings', initial: { quantity: '8', token: 'supplied' } }, stage);
            yield* press('escape');
            assert.deepStrictEqual(root.root.emitted, [{ _tag: 'Cancelled' }]);
        }),
    );
});
