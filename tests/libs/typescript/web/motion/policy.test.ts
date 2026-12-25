import { assert, it } from '@effect/vitest';
import { MotionPolicy } from '@rasm/web-motion/policy';
import { Effect, Schema } from 'effect';
import { Html, HtmlServer } from 'effect/ui/html';

// --- [FIXTURES] ------------------------------------------------------------------------

const Policy = Schema.Literals(['system', 'reduced', 'none']);

const Reader = Html.component({ name: 'Reader', props: Schema.Struct({}), model: Schema.Null, message: Schema.Never, reads: { motion: { provider: MotionPolicy, optional: true } } }).make({ init: () => null, update: ($) => $.model, view: (h) => h.output(h.reads.motion ?? 'unset') });

const Nested = Html.component({ name: 'Nested', props: Schema.Struct({ outer: Policy, inner: Policy }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => MotionPolicy(h, { key: 'outer', props: { policy: h.props.outer }, view: (outer) => outer.region(h.main).children(MotionPolicy(h, { key: 'inner', props: { policy: h.props.inner }, view: (inner) => inner.region(h.section).children(Reader(h, { key: 'reader', props: {} })) })) }),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { outer: 'none', inner: 'reduced', shared: 'none' },
    { outer: 'reduced', inner: 'none', shared: 'none' },
    { outer: 'reduced', inner: 'system', shared: 'reduced' },
    { outer: 'system', inner: 'system', shared: 'system' },
] as const)(
    'shares $shared from a region of $inner inside one of $outer',
    Effect.fnUntraced(function* ({ outer, inner, shared }) {
        const { html } = yield* HtmlServer.renderToHtml(Nested, { outer, inner });
        assert.include(html, `>${shared}</output>`);
    }),
);
