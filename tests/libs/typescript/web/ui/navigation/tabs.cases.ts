import { NavigationTabs } from '@rasm/web-ui/navigation/tabs';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ ChangedCurrent: { id: Schema.String }, ClosedTab: { id: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Documents = Html.component({
    name: 'Documents',
    props: Schema.Struct({ names: Schema.NonEmptyArray(Schema.String), disabled: Schema.optional(Schema.String), height: Schema.optional(Schema.Literals(['current', 'longest'])), presentation: Schema.optional(Schema.Literals(['tray', 'line'])), dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])) }),
    model: Schema.Struct({ names: Schema.NonEmptyArray(Schema.String), log: Schema.Array(Schema.String) }),
    message: Message,
}).make({
    init: ({ props: { names } }) => ({ names, log: [] }),
    update: {
        ChangedCurrent: ($, { id }) => $.evolve({ log: (log) => Array.append(log, id) }),
        ClosedTab: ($, { id }) =>
            Array.match(
                Array.filter($.model.names, (name) => name !== id),
                { onEmpty: () => $.model, onNonEmpty: (names) => $.evolve({ names }) },
            ),
    },
    view: (h, { names, log }) => {
        const { disabled, height, presentation, dir } = h.props;
        return h.div
            .attr('dir', dir)
            .style({ inlineSize: '320px' })
            .children(
                NavigationTabs(h, {
                    label: 'Documents',
                    height,
                    presentation,
                    onCurrent: (id) => Message.ChangedCurrent({ id }),
                    tabs: Array.map(names, (name, index) => ({
                        id: name,
                        label: name,
                        disabled: name === disabled ? 'Nothing in it yet' : undefined,
                        children: () => h.p.style({ blockSize: `${(index + 1) * 40}px`, margin: '0' }).children(`Contents of ${name}`, h.button.on('click', Message.ClosedTab({ id: name })).children(`Close ${name}`)),
                    })),
                }),
                h.p('Below the tabs'),
                h.output.attr('aria-label', 'Reports').children(log.join(' ')),
            );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const NavigationTabsCases = Case.make(Documents, {
    three: { props: { names: ['Plan', 'Section', 'Detail'] } },
    disabled: { props: { names: ['Plan', 'Section', 'Detail'], disabled: 'Section', presentation: 'tray' } },
    longest: { props: { names: ['Plan', 'Section', 'Detail'], height: 'longest' } },
    twelve: { props: { names: ['Site', 'Ground', 'First', 'Second', 'Roof', 'North', 'East', 'South', 'West', 'Stair', 'Window', 'Joint'] } },
    twelvePersian: { props: { names: ['Site', 'Ground', 'First', 'Second', 'Roof', 'North', 'East', 'South', 'West', 'Stair', 'Window', 'Joint'], dir: 'rtl' } },
    persian: { props: { names: ['نقشه', 'برش', 'جزئیات'], dir: 'rtl', presentation: 'tray' } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { NavigationTabsCases };
