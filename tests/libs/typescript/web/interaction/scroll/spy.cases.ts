import { ScrollSpy } from '@rasm/web-interaction/scroll/spy';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Rested: { event: ScrollSpy.Event } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Chapters = Html.component({
    name: 'Chapters',
    props: Schema.Struct({ chapters: Schema.Array(Schema.Struct({ id: Schema.String, length: Schema.Finite })), axis: Schema.Literals(['inline', 'block']), requested: Schema.optional(Schema.String), dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])) }),
    model: Schema.Struct({ log: Schema.Array(Schema.String) }),
    message: Message,
}).make({
    init: () => ({ log: [] }),
    update: { Rested: ($, { event }) => $.evolve({ log: [...$.model.log, `${event.id}${event.scrolled ? '' : ' at rest'}`] }) },
    view: (h, { log }) => {
        const { chapters, axis, dir = 'ltr', requested } = h.props;
        const inline = axis === 'inline';
        return h.div.attr('dir', dir).children(
            h.div
                .attrs({ 'data-testid': 'scroller', tabindex: '0' })
                .style({ display: inline ? 'flex' : 'block', blockSize: '200px', inlineSize: '300px', overflow: 'auto', scrollPaddingBlockStart: '20px' })
                .onMount(ScrollSpy({ item: 'data-chapter', axis, requested }).pipe(Mount.map((event) => Message.Rested({ event }))))
                .children(
                    chapters.map(({ id, length }) =>
                        h.section
                            .key(id)
                            .attrs({ 'data-chapter': id })
                            .style({ flex: 'none', [inline ? 'inlineSize' : 'blockSize']: `${length}px` })
                            .children(id),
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

const ScrollSpyCases = Case.make(Chapters, { block: { props: { chapters, axis: 'block' } }, requested: { props: { chapters, axis: 'block', requested: 'detail' } }, mirrored: { props: { chapters, axis: 'inline', dir: 'rtl' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrollSpyCases };
