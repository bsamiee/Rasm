import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { HostingError } from '@rasm/web-hosting/errors';
import { hydrate } from '@rasm/web-hosting/html/hydrate';
import { Effect, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const Sheet = Html.component({ name: 'Sheet', props: Schema.Struct({ title: Schema.String }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.h1(h.props.title),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { label: 'missing container', root: null, state: { textContent: '{}' }, reason: 'Missing', subject: '#drawing' },
    { label: 'missing state', root: {}, state: null, reason: 'Missing', subject: '#drawing-state' },
    { label: 'malformed JSON', root: {}, state: { textContent: '{' }, reason: 'Invalid', subject: '#drawing-state' },
    { label: 'non-record JSON', root: {}, state: { textContent: '[1,2]' }, reason: 'Invalid', subject: '#drawing-state' },
])(
    'refuses hydration when the document has $label',
    Effect.fnUntraced(function* ({ root, state, reason, subject }) {
        yield* Effect.acquireRelease(
            Effect.sync(() => vi.stubGlobal('document', { querySelector: (selector: string) => (selector === '#drawing' ? root : null), getElementById: (id: string) => (id === 'drawing-state' ? state : null) })),
            () => Effect.sync(() => vi.unstubAllGlobals()),
        );
        const failure = yield* Effect.flip(hydrate(Sheet, { container: '#drawing', stateId: 'drawing-state' }));
        assertInstanceOf(failure, HostingError);
        assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason, subject });
    }),
);
