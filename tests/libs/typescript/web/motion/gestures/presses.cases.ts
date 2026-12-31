import { Presses } from '@rasm/web-motion/gestures/presses';
import { Duration, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const glow = 'radial-gradient(circle at calc(50% + var(--press-x) * 50%) calc(50% + var(--press-y) * 50%), color-mix(in oklab, white calc(var(--press-depth) * 60%), var(--color-accent-fill, teal)), var(--color-accent-fill, teal) calc(20% + var(--press-progress) * 80%))';
const plate = { color: 'var(--color-neutral-text, black)', background: 'var(--color-panel, whitesmoke)' };

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ presses: Presses.Args, motion: Schema.optionalKey(Schema.Literals(['reduced'])), ambient: Schema.optionalKey(Schema.Literals(['paused'])) });

// --- [FIXTURES] ------------------------------------------------------------------------

const Pad = Html.component({ name: 'Pad', props: Options, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.section
            .attrs({ 'aria-label': 'Pad', role: 'group', 'data-press': '', 'data-motion': h.props.motion })
            .style({ '--motion-ambient': h.props.ambient, position: 'relative', display: 'grid', placeItems: 'end', placeContent: 'space-between stretch', inlineSize: '400px', blockSize: '200px', background: glow })
            .onMount(Presses(h.props.presses))
            .children(
                h.span
                    .attrs({ 'aria-label': 'Backdrop', role: 'img', 'data-press': '' })
                    .style({ position: 'absolute', insetBlock: '0', insetInlineEnd: '0', inlineSize: '200px', background: glow, pointerEvents: 'none' })
                    .onMount(Presses({ ...h.props.presses, area: 'section' })),
                h.label.style({ ...plate, position: 'relative', blockSize: '50px' }).children(h.input.attrs({ type: 'checkbox' }), 'Loud'),
                h.button.attrs({ 'data-press': '' }).style({ position: 'relative', inlineSize: '100px', blockSize: '50px', background: glow }).onMount(Presses({})).children(h.span.style(plate).children('Save')),
            ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PressesCases = Case.make(Pad, {
    lasting: { props: { presses: {} } },
    brief: { props: { presses: { lifetime: Duration.millis(200) } } },
    few: { props: { presses: { limit: 3 } } },
    everywhere: { props: { presses: { ignore: '' } } },
    trail: { props: { presses: { limit: 7, trail: { spacing: 50, strength: 0.3 } } } },
    pulse: { props: Options.make({ presses: { lifetime: Duration.minutes(1), repeat: { interval: Duration.seconds(2), position: [0, -1], strength: 0.5 } } }) },
    chance: { props: { presses: { lifetime: Duration.minutes(1), repeat: { interval: Duration.seconds(2) } } } },
    progress: { props: { presses: { progress: Duration.seconds(1) } } },
    reduced: { props: Options.make({ motion: 'reduced', presses: { trail: { spacing: 50 }, repeat: { interval: Duration.seconds(2) } } }) },
    paused: { props: Options.make({ ambient: 'paused', presses: { repeat: { interval: Duration.seconds(2) } } }) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PressesCases };
