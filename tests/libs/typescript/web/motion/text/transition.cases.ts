import { TextTransition } from '@rasm/web-motion/text/transition';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Next: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Caption = Html.component({
    name: 'Caption',
    props: Schema.Struct({ texts: Schema.Array(Schema.String), style: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), around: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), lang: Schema.optionalKey(Schema.String), options: Schema.optionalKey(TextTransition.Args) }),
    model: Schema.Struct({ at: Schema.Int }),
    message: Message,
}).make({
    init: () => ({ at: 0 }),
    update: { Next: ($) => $.set({ at: ($.model.at + 1) % $.props.texts.length }) },
    view: (h, { at }) => {
        const { texts, style = {}, around = {}, lang, options = {} } = h.props;
        return h.div
            .attr('lang', lang)
            .style({ font: '40px/52px sans-serif', inlineSize: '640px', padding: '40px', ...around })
            .children(
                h.button.on('click', Message.Next()).style({ font: '16px/20px sans-serif' }).children('Next'),
                h.p
                    .attr('role', 'status')
                    .style({ margin: '0', whiteSpace: 'pre-line', ...style })
                    .attr('data-stagger', options.enter === undefined ? undefined : '')
                    .onMount(TextTransition(options))
                    .children(texts[at] ?? ''),
            );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TextTransitionCases = Case.make(Caption, {
    label: { props: { texts: ['Copy link', 'Copied link'] } },
    replaced: { props: { texts: ['Draft', 'Sent'], style: { inlineSize: '200px', background: 'white', color: 'black' } } },
    centered: { props: { texts: ['Copy link', 'Copied link'], style: { textAlign: 'center' } } },
    ended: { props: { texts: ['999', '1,000'], style: { textAlign: 'end' } } },
    kerned: { props: { texts: ['AVATAR Typo office', 'AVAST Type fifty'] } },
    wrapped: { props: { texts: ['Glued laminated timber on concrete plinths', 'Cross laminated timber on tall concrete plinths'], around: { inlineSize: '300px' } } },
    long: { props: { texts: ['Glued', 'Cross laminated'].map((first) => `${first} ${Array.makeBy(800, (at) => `beam ${at * 37}`).join(' ')}`), style: { font: '16px/24px sans-serif' } } },
    lines: { props: { texts: ['alpha bravo\ncharlie delta', 'charlie delta\nalpha bravo'] } },
    scaled: { props: { texts: ['Copy link', 'Copied link'], around: { scale: '0.8' } } },
    turned: { props: { texts: ['Copy link', 'Copied link'], around: { rotate: '10deg' } } },
    hebrew: { props: { texts: ['מצאנו 12 תוצאות', 'מצאנו 13 תוצאות'], lang: 'he' } },
    persian: { props: { texts: ['۱٬۲۹۹ پیام خوانده نشده', '۱٬۳۰۱ پیام خوانده شده'], lang: 'fa', around: { direction: 'rtl' } } },
    joined: { props: { texts: ['کتاب خوب', 'کتابی خوب'], lang: 'fa', around: { direction: 'rtl' } } },
    price: { props: { texts: ['€1,299.50', '€1,301.25', '€980.00'] } },
    clock: { props: { texts: ['12:59:58', '12:59:59', '13:00:00'] } },
    risen: { props: { texts: ['Draft', 'Sent'], options: TextTransition.Args.make({ enter: { y: '0.35em', filter: 'blur(0.1em)' }, exit: { y: '-0.35em' } }) } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextTransitionCases };
