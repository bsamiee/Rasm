import { TransitionPattern } from '@rasm/web-motion/transition-pattern';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ pattern: TransitionPattern });

const Message = UiSchema.TaggedEnum({ Went: { page: Schema.Int } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Pages = Html.component({ name: 'Pages', props: Props, model: Schema.Struct({ page: Schema.Int }), message: Message }).make({
    init: () => ({ page: 1 }),
    update: { Went: ($, { page }) => $.set({ page }).viewTransition(TransitionPattern.types($.model.page, page)) },
    view: (h, { page }) =>
        h.main.children(
            h.button.on('click', Message.Went({ page: page - 1 })).children('Back'),
            h.button.on('click', Message.Went({ page: page + 1 })).children('On'),
            h.section.style({ ...TransitionPattern.style(h.props.pattern, 'page'), inlineSize: '400px', blockSize: '200px', background: 'var(--color-panel, whitesmoke)' }).children(h.output(`Page ${page}`)),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TransitionPatternCases = Case.make(Pages, { sharedAxis: { props: Props.make({ pattern: 'shared-axis' }) }, fadeThrough: { props: Props.make({ pattern: 'fade-through' }) }, containerTransform: { props: Props.make({ pattern: 'container-transform' }) } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { TransitionPatternCases };
