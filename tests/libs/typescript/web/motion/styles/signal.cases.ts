import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ phase: Schema.Literals(['infinite', 'alternate', 'once', 'progress']) });

// --- [FIXTURES] ------------------------------------------------------------------------

const Dial = Html.component({ name: 'Dial', props: Options, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.section
            .attrs({ tabindex: '0', 'aria-label': 'Frame' })
            .style({ blockSize: '200px', inlineSize: '240px', overflow: 'auto' })
            .children(
                h.div
                    .style({ paddingBlock: h.props.phase === 'progress' ? '300px' : '50px' })
                    .children(h.div.attrs({ 'data-phase': h.props.phase, role: 'img', 'aria-label': 'Dial' }).style({ blockSize: '100px', inlineSize: '100px', borderRadius: '50%', background: 'conic-gradient(var(--color-accent-fill, teal) calc(var(--phase) * 1turn), var(--color-panel, silver) 0)' })),
            ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SignalCases = Case.make(Dial, { infinite: { props: Options.make({ phase: 'infinite' }) }, alternate: { props: Options.make({ phase: 'alternate' }) }, once: { props: Options.make({ phase: 'once' }) }, progress: { props: Options.make({ phase: 'progress' }) } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { SignalCases };
