import { Marquee } from '@rasm/web-motion/marquee';
import { Duration, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ ...Marquee.Props.fields, extent: Schema.Finite, direction: Schema.optionalKey(Schema.Literals(['ltr', 'rtl'])), held: Schema.optionalKey(Schema.Boolean), linked: Schema.optionalKey(Schema.Boolean) });

const Message = UiSchema.TaggedEnum({ Started: {}, Paced: {}, Followed: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Band = Html.component({ name: 'Band', props: Props, model: Schema.Struct({ held: Schema.Boolean, slow: Schema.Boolean, followed: Schema.Int }), message: Message }).make({
    init: ({ props }) => ({ held: props.held ?? false, slow: false, followed: 0 }),
    update: { Started: ($) => $.evolve({ held: false }), Followed: ($) => $.evolve({ followed: $.model.followed + 1 }), Paced: ($) => $.evolve({ slow: !$.model.slow }) },
    view: (h, { held, slow, followed }) =>
        h.section
            .attrs({ 'aria-label': 'Band', dir: h.props.direction ?? 'ltr' })
            .style({ inlineSize: '400px' })
            .children(
                Marquee(h, {
                    props: { ...Struct.omit(h.props, ['extent', 'direction', 'held', 'linked']), ...(held && { trigger: 'none' }), ...(slow && { speed: 20 }) },
                    view: ({ root, track, copy, copies }) =>
                        root(h.div).children(
                            track(h.div).children(
                                copies.map((at) =>
                                    copy(h.div.key(`${at}`), at)
                                        .attr('data-strip', '')
                                        .style({ inlineSize: `${h.props.extent}px`, blockSize: '40px', boxSizing: 'border-box', border: '1px solid var(--color-separator-strong, slategray)', overflow: 'clip', whiteSpace: 'nowrap' })
                                        .children('Reading room, second floor ', h.props.linked === true ? h.a.attr('href', '#plan').on('click', Message.Followed(), { preventDefault: true }).children('Plan') : undefined),
                                ),
                            ),
                        ),
                }),
                h.button.on('click', Message.Paced()).children(slow ? 'Speed up' : 'Slow down'),
                h.output(`${followed}`),
                held ? h.button.on('click', Message.Started()).children('Start') : undefined,
            ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const MarqueeCases = Case.make(Band, {
    wrap: { props: Props.make({ extent: 100, gap: 20, speed: 60, fade: 24 }) },
    rightToLeft: { props: Props.make({ extent: 100, gap: 20, speed: 60, direction: 'rtl' }) },
    bounce: { props: Props.make({ extent: 500, travel: 'bounce', speed: 100, pause: Duration.seconds(1) }) },
    cutOff: { props: Props.make({ extent: 500, gap: 32, overflow: true, pause: Duration.millis(1500), trigger: 'hover', fade: 12 }) },
    held: { props: Props.make({ extent: 100, gap: 20, held: true }) },
    linked: { props: Props.make({ extent: 360, gap: 20, linked: true }) },
    fitting: { props: Props.make({ extent: 300, gap: 32, overflow: true }) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MarqueeCases };
