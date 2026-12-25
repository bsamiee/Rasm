import { ActionToolbar } from '@rasm/web-ui/actions/toolbar';
import { Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Did: { what: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const act = (label: string) => ({ label, message: Message.Did({ what: label }) });

const Tools = Html.component({ name: 'Tools', model: Schema.Struct({ done: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ done: [] }),
    update: { Did: ($, { what }) => $.evolve({ done: (held) => [...held, what] }) },
    view: (h, { done }) => {
        const icon = h.span.attr('aria-hidden', 'true').children('+');
        return h.div.children(
            ActionToolbar(h, {
                label: 'Drawing',
                grows: 1.5,
                actions: [
                    { ...act('Rectangle'), leading: icon, collapse: 'icon' },
                    { ...act('Ellipse'), leading: icon, collapse: 'label' },
                    { ...act('Duplicate'), collapse: 'menu' },
                    { ...act('Bring forward'), collapse: 'menu' },
                    act('Undo'),
                ],
            }),
            h.output.attr('aria-label', 'Done').children(done.join(' ')),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ToolbarCases = Case.make(Tools, { plain: { layer: AtomRegistry.layer } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToolbarCases };
