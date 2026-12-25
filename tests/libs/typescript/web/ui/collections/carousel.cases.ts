import { Locale } from '@rasm/intl/locale';
import { Carousel } from '@rasm/web-ui/collections/carousel';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Moved: { id: Schema.String }, Reversed: {}, RequestedLast: {} });

const Boarded = Schema.Struct({ names: Schema.NonEmptyArray(Schema.String), current: Schema.optional(Schema.String), controlled: Schema.optional(Schema.Boolean), slidesPerView: Schema.optional(Schema.Finite), dots: Schema.optional(Schema.Boolean), wrap: Schema.optional(Schema.Boolean), locale: Locale });

// --- [FIXTURES] ------------------------------------------------------------------------

const Boards = Html.component({ name: 'Boards', props: Boarded, model: Schema.Struct({ names: Schema.NonEmptyArray(Schema.String), current: Schema.optional(Schema.String), log: Schema.Array(Schema.String) }), message: Message }).make({
    init: ({ props: { names, current } }) => ({ names, current, log: [] }),
    update: { Moved: ($, { id }) => $.evolve({ current: id, log: (log) => Array.append(log, id) }), Reversed: ($) => $.evolve({ names: Array.reverse($.model.names) }), RequestedLast: ($) => $.evolve({ current: Array.lastNonEmpty($.model.names) }) },
    view: (h, { names, current, log }) => {
        const { controlled = true, slidesPerView, dots, wrap, locale } = h.props;
        return LocaleProvider(h, {
            props: { locale },
            view: ({ lang, dir }) =>
                h.div
                    .attrs({ lang, dir })
                    .children(
                        h.div
                            .style({ inlineSize: '300px' })
                            .children(Carousel(h, { label: 'Boards', slides: Array.map(names, (name) => ({ id: name, children: h.p.style({ blockSize: '80px' }).children(h.button.children(name)) })), current: controlled ? current : undefined, onCurrent: (id) => Message.Moved({ id }), slidesPerView, dots, wrap })),
                        h.button.on('click', Message.Reversed()).children('Reverse the order'),
                        h.button.on('click', Message.RequestedLast()).children('Show the last'),
                        h.output.attr('aria-label', 'Reports').children(log.join(' ')),
                    ),
        });
    },
});

const names = ['Plan', 'Section', 'Detail'] as const;

const locale = new Intl.Locale('en');

// --- [COMPOSITION] ---------------------------------------------------------------------

const CarouselCases = Case.make(Boards, {
    english: { props: { names, current: 'Detail', locale } },
    persian: { props: { names, current: 'Detail', locale: new Intl.Locale('fa') } },
    uncontrolled: { props: { names, controlled: false, wrap: true, locale } },
    tenSlides: { props: { names: ['One', 'Two', 'Three', 'Four', 'Five', 'Six', 'Seven', 'Eight', 'Nine', 'Ten'], current: 'One', locale } },
    pages: { props: { names: ['One', 'Two', 'Three', 'Four', 'Five'], slidesPerView: 2, dots: true, locale } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CarouselCases };
