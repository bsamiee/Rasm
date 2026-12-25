import { MotionPolicy } from '@rasm/web-motion/policy';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ outer: MotionPolicy.Policy, inner: MotionPolicy.Policy });

// --- [FIXTURES] ------------------------------------------------------------------------

const Reader = Html.component({ name: 'Reader', props: Schema.Struct({ label: Schema.String }), model: Schema.Null, message: Schema.Never, reads: { motion: { provider: MotionPolicy, optional: true } } }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.output.attr('aria-label', h.props.label).children(h.reads.motion ?? 'unset'),
});

const Regions = Html.component({ name: 'Regions', props: Props, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        MotionPolicy(h, {
            key: 'outer',
            props: { policy: h.props.outer },
            view: (outer) => outer.region(h.main).children(Reader(h, { key: 'outer', props: { label: 'Outer' } }), MotionPolicy(h, { key: 'inner', props: { policy: h.props.inner }, view: (inner) => inner.region(h.section).children(Reader(h, { key: 'inner', props: { label: 'Inner' } })) })),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const MotionPolicyCases = Case.make(Regions, {
    followed: { props: Props.make({ outer: 'system', inner: 'system' }) },
    stopped: { props: Props.make({ outer: 'disabled', inner: 'reduced' }) },
    stoppedInside: { props: Props.make({ outer: 'reduced', inner: 'disabled' }) },
    reducedAround: { props: Props.make({ outer: 'reduced', inner: 'system' }) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MotionPolicyCases };
