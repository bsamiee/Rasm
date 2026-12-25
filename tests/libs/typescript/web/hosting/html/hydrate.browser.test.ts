import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { attachElement } from '@rasm/testing/web/attach-element';
import { HostingError } from '@rasm/web-hosting/errors';
import { hydrate } from '@rasm/web-hosting/html/hydrate.browser';
import { Effect, Schema } from 'effect';
import { Html } from 'effect/ui/html';

// --- [FIXTURES] ------------------------------------------------------------------------

const Sheet = Html.component({ name: 'Sheet', props: Schema.Struct({ title: Schema.String }), model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => h.h1(h.props.title) });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { label: 'no element matching its container', root: 'sheet', stateId: 'drawing-state', state: '{}', reason: 'Missing', subject: '#drawing' },
    { label: 'no state element', root: 'drawing', stateId: 'sheet-state', state: '{}', reason: 'Missing', subject: '#drawing-state' },
    { label: 'state JSON that is an array', root: 'drawing', stateId: 'drawing-state', state: '[1,2]', reason: 'Invalid', subject: '#drawing-state' },
    { label: 'state JSON cut short', root: 'drawing', stateId: 'drawing-state', state: '{"title":', reason: 'Invalid', subject: '#drawing-state' },
])(
    'refuses to hydrate a document with $label',
    Effect.fnUntraced(function* ({ root, stateId, state, reason, subject }) {
        const [container, script] = yield* Effect.all([attachElement('div', { id: root, textContent: 'Server drawing' }), attachElement('script', { id: stateId, type: 'application/json', textContent: state })]);
        const original = container.firstChild;
        const failure = yield* Effect.flip(hydrate(Sheet, { container: '#drawing', stateId: 'drawing-state' }));

        assertInstanceOf(failure, HostingError);
        assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason, subject });
        assert.strictEqual(container.firstChild, original);
        assert.strictEqual(script.textContent, state);
    }),
);
