import { ScrollSpy } from '@rasm/web-interaction/scroll/spy';
import { Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Rested: { event: ScrollSpy.Event } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Chapters = Html.component({
    name: 'Chapters',
    props: Schema.Struct({
        chapters: Schema.Array(Schema.Struct({ id: Schema.String, length: Schema.Finite })),
        axis: Schema.Literals(['inline', 'block']),
        requested: Schema.optional(Schema.String),
        dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])),
        introduction: Schema.optional(Schema.Finite),
        table: Schema.optional(Schema.Finite),
        isPage: Schema.optional(Schema.Boolean),
    }),
    model: Schema.Struct({ log: Schema.Array(Schema.String) }),
    message: Message,
}).make({
    init: () => ({ log: [] }),
    update: { Rested: ($, { event }) => $.evolve({ log: [...$.model.log, `${Option.getOrElse(event.id, () => 'nothing')}${event.scrolled ? '' : ' at rest'}`] }) },
    view: (h, { log }) => {
        const { chapters, axis, dir = 'ltr', requested, introduction = 0, table, isPage } = h.props;
        const inline = axis === 'inline';
        return h.div.attr('dir', dir).children(
            h.div
                .attrs({ 'data-testid': 'scroller', tabindex: '0' })
                .style(isPage === true ? {} : { display: inline ? 'flex' : 'block', blockSize: '200px', inlineSize: '300px', overflow: 'auto', scrollPaddingBlockStart: '20px' })
                .onMount(ScrollSpy({ item: 'data-chapter', axis, requestedSection: requested }).pipe(Mount.map((event) => Message.Rested({ event }))))
                .children(
                    h.div
                        .attr('tabindex', table === undefined ? undefined : '0')
                        .style({ display: inline ? 'contents' : 'block', overflowX: table === undefined ? undefined : 'auto', paddingBlockStart: `${introduction}px` })
                        .children(
                            chapters.map(({ id, length }) =>
                                h.section
                                    .key(id)
                                    .attrs({ id, 'data-chapter': id })
                                    .style({ flex: 'none', [inline ? 'inlineSize' : 'blockSize']: `${length}px` })
                                    .children(id, table === undefined ? undefined : h.div.style({ inlineSize: `${table}px` }).children('Schedule')),
                            ),
                        ),
                ),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
        );
    },
});

const chapters = [
    { id: 'plan', length: 300 },
    { id: 'section', length: 300 },
    { id: 'detail', length: 60 },
    { id: 'notes', length: 60 },
];

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScrollSpyCases = Case.make(Chapters, {
    block: { props: { chapters, axis: 'block' } },
    requested: { props: { chapters, axis: 'block', requested: 'detail' } },
    introduced: { props: { chapters, axis: 'block', introduction: 300 } },
    wide: { props: { chapters, axis: 'block', table: 900 } },
    mirrored: { props: { chapters, axis: 'inline', dir: 'rtl' } },
    short: { props: { chapters: chapters.slice(2), axis: 'block' } },
    page: { props: { chapters, axis: 'block', isPage: true } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrollSpyCases };
