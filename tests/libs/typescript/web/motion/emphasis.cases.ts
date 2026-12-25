import { Emphasis } from '@rasm/web-motion/emphasis';
import { Duration, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ ...Struct.omit(Emphasis.Args.fields, ['trigger']), endless: Schema.optionalKey(Schema.Boolean) });

const Message = UiSchema.TaggedEnum({ Pressed: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Badge = Html.component({ name: 'Badge', props: Props, model: Schema.Struct({ count: Schema.Int }), message: Message }).make({
    init: () => ({ count: 0 }),
    update: { Pressed: ($) => $.evolve({ count: $.model.count + 1 }) },
    view: (h, { count }) => {
        const { endless = false, ...options } = h.props;
        return h.div.children(
            h.button.on('click', Message.Pressed()).children('Count up'),
            h.div
                .attrs({ role: 'img', 'aria-label': 'Badge' })
                .style({ inlineSize: '100px', blockSize: '40px', opacity: '0.8', background: 'linear-gradient(90deg, var(--color-accent-fill, teal) calc(var(--phase) * 100%), var(--color-accent-tint, powderblue) 0)' })
                .onMount(Emphasis({ ...options, trigger: endless ? count % 2 === 1 : count })),
            h.output(`${count}`),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const EmphasisCases = Case.make(Badge, {
    pulse: { props: Props.make({ keyframe: { scale: 1.2 } }) },
    shake: { props: Props.make({ keyframe: { x: '6px' }, cycles: 3 }) },
    flash: { props: Props.make({ keyframe: { opacity: 0.4 }, iterations: 2 }) },
    fill: { props: Props.make({}) },
    cooled: { props: Props.make({ keyframe: { scale: 1.2 }, duration: Duration.minutes(10), cooldown: Duration.seconds(5) }) },
    endless: { props: Props.make({ keyframe: { rotate: '6deg' }, cycles: 2, endless: true }) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { EmphasisCases };
