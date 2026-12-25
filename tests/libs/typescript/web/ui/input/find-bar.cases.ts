import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { FindBar } from '@rasm/web-ui/input/find-bar';
import { FindQuery } from '@rasm/web-ui/input/find-query';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Sought: { query: FindQuery }, Read: { text: Schema.String }, Replaced: { text: Schema.String }, Stepped: { direction: Schema.Int }, Closed: {}, Revised: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Specification = Html.component({ name: 'Specification', props: Schema.Struct({ mode: Schema.Literals(['prose', 'draft', 'remote', 'dialog']) }), model: Schema.Struct({ query: FindQuery, text: Schema.String, isOpen: Schema.Boolean, steps: Schema.Int, isRevised: Schema.Boolean }), message: Message }).make({
    init: ({ props }) => ({ query: FindQuery.empty, text: props.mode === 'draft' || props.mode === 'dialog' ? 'Wall A, wall B, floor' : '', isOpen: true, steps: 0, isRevised: false }),
    update: {
        Sought: ($, { query }) => $.evolve({ query }),
        Read: ($, { text }) => $.evolve({ text }),
        Replaced: ($, { text }) => $.evolve({ text }),
        Stepped: ($, { direction }) => $.evolve({ steps: $.model.steps + direction }),
        Closed: ($) => $.evolve({ isOpen: false }),
        Revised: ($) => $.evolve({ isRevised: true }),
    },
    view: (h, { query, text, isOpen, steps, isRevised }) => {
        const { mode } = h.props;
        const common = { query, onUpdate: (next: FindQuery) => Message.Sought({ query: next }), onClose: Message.Closed() };
        const bars = {
            prose: () => FindBar(h, { ...common, source: text }),
            draft: () => FindBar(h, { ...common, source: text, onReplace: (edit) => Message.Replaced({ text: edit.text }) }),
            dialog: () =>
                h.div
                    .attrs({ role: 'dialog', 'aria-modal': 'true', 'aria-label': 'Drawing' })
                    .onMount(KeyScope({ scope: 'dialog', active: true, exclusive: true }))
                    .children(FindBar(h, { ...common, source: text })),
            remote: () => FindBar(h, { ...common, source: { count: 7, activeIndex: steps, isSearching: steps === 2 }, options: ['caseSensitive', 'matchDiacritics'], onStep: (direction) => Message.Stepped({ direction }) }),
        };
        return h.main.children(
            isOpen ? bars[mode]() : undefined,
            mode === 'prose'
                ? h.article
                      .attrs({ 'aria-label': 'Specification', tabindex: '0' })
                      .style({ blockSize: '120px', overflow: 'auto' })
                      .onMount(FindBar.Highlight({ query }).pipe(Mount.map((content) => Message.Read(content))))
                      .children(h.h2.children('Dry', 'wall'), h.p.children('Each ', h.em.children('wa'), 'll stands on a floor.'), h.div.style({ blockSize: '600px' }), h.p.children('The last wall.'), isRevised ? h.p.children('A new wall.') : undefined)
                : h.output.attr('aria-label', 'Text').children(text),
            h.button.on('click', Message.Revised()).children('Revise'),
            h.output.attr('aria-label', 'State').children(isOpen ? 'open' : 'closed'),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FindBarCases = Case.make(Specification, { prose: { props: { mode: 'prose' } }, draft: { props: { mode: 'draft' } }, remote: { props: { mode: 'remote' } }, dialog: { props: { mode: 'dialog' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FindBarCases };
