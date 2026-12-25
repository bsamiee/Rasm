import { InputChoice } from '@rasm/web-ui/input/choice';
import { InputCombobox } from '@rasm/web-ui/input/combobox';
import { InputSelect } from '@rasm/web-ui/input/select';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Material = Schema.Struct({ id: Schema.Int, finish: Schema.String });

const Message = UiSchema.TaggedEnum({ Chose: { value: Material }, Cleared: {}, Tagged: { tags: Schema.Array(Schema.String) }, Created: { tag: Schema.String }, Highlighted: { value: Schema.NullOr(Material) } });

const WordsMessage = UiSchema.TaggedEnum({ Chose: { value: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const materials = [
    { id: 'matt', value: { id: 4, finish: 'matt' }, label: 'Limestone', description: 'Honed matte finish' },
    { id: 'polished', value: { id: 7, finish: 'polished' }, label: 'Marble', disabled: 'Sold out' },
    { id: 'brushed', value: { id: 9, finish: 'brushed' }, label: 'Steel' },
];

const MaterialForm = Html.component({
    name: 'MaterialForm',
    props: Schema.Struct({ control: Schema.Literals(['choice', 'select', 'combobox']), presentation: Schema.optional(Schema.Literals(['list', 'segments', 'cards'])), tags: Schema.optional(Schema.Boolean), clearable: Schema.optional(Schema.Boolean), busy: Schema.optional(Schema.Boolean) }),
    model: Schema.Struct({ value: Schema.NullOr(Material), highlighted: Schema.NullOr(Material), tags: Schema.Array(Schema.String), tagOptions: Schema.Array(Schema.String) }),
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => ({ value: null, highlighted: null, tags: [], tagOptions: ['Concrete', 'Glass', 'École', 'Oak'] }),
    update: {
        Chose: ($, { value }) => $.evolve({ value }),
        Cleared: ($) => $.evolve({ value: null }),
        Tagged: ($, { tags }) => $.evolve({ tags }),
        Created: ($, { tag }) => $.evolve({ tagOptions: [...$.model.tagOptions, tag], tags: [...$.model.tags, tag] }),
        Highlighted: ($, { value }) => $.evolve({ highlighted: value }),
    },
    view: (h, { value, highlighted, tags, tagOptions }) => {
        const { control, presentation, tags: isMultiple = false, clearable = false, busy = false } = h.props;
        const field = {
            label: 'Material',
            description: 'Choose surface finish',
            required: !clearable,
            busy,
            value,
            options: materials,
            errors: value === null && !clearable ? ['Selection required'] : [],
            onCommit: (next: typeof Material.Type) => Message.Chose({ value: next }),
            onClear: clearable ? Message.Cleared() : undefined,
        };
        const labels = { label: 'Tags', multiple: true as const, limit: 3, value: tags, options: tagOptions.map((tag) => ({ value: tag, label: tag })), onCommit: (next: readonly string[]) => Message.Tagged({ tags: next }) };
        const onHighlight = (next: typeof Material.Type | null) => Message.Highlighted({ value: next });
        const drawTags = { combobox: () => InputCombobox(h, { ...labels, creatable: (tag) => Message.Created({ tag }) }), select: () => InputSelect(h, labels), choice: () => InputChoice(h, labels) };
        const drawMaterial = { combobox: () => InputCombobox(h, { ...field, onHighlight }), select: () => InputSelect(h, { ...field, onHighlight }), choice: () => InputChoice(h, { ...field, presentation, keys: 'letters' }) };
        return h.div.children((isMultiple ? drawTags : drawMaterial)[control](), h.output.attr('aria-label', 'Value').children(isMultiple ? tags.join(' ') : (value?.finish ?? 'none')), h.output.attr('aria-label', 'Highlighted').children(highlighted?.finish ?? 'none'));
    },
});

const ReasonForm = Html.component({ name: 'ReasonForm', model: Schema.Struct({ value: Schema.NullOr(Schema.String) }), message: WordsMessage, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => ({ value: null }),
    update: { Chose: (_, { value }) => ({ value }) },
    view: (h, { value }) =>
        h.div.children(
            InputChoice<string, typeof WordsMessage.Type>(h, { label: 'Reason', options: { late: 'Too late', dear: 'Too dear' }, other: { label: 'Another reason', parse: (text) => text }, value, onCommit: (next) => WordsMessage.Chose({ value: next }) }),
            h.output.attr('aria-label', 'Value').children(value ?? 'none'),
        ),
});

const PlaceForm = Html.component({ name: 'PlaceForm', model: Schema.Struct({ value: Schema.String }), message: WordsMessage, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => ({ value: '' }),
    update: { Chose: (_, { value }) => ({ value }) },
    view: (h, { value }) => h.div.children(InputCombobox(h, { allowsCustomValue: true, autocomplete: 'both', label: 'Place', options: { Rome: 'Rome', Rotterdam: 'Rotterdam' }, value, onUpdate: (next) => WordsMessage.Chose({ value: next }) }), h.output.attr('aria-label', 'Value').children(value)),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const OptionsCases = {
    ...Case.make(MaterialForm, {
        choice: { props: { control: 'choice' } },
        segments: { props: { control: 'choice', presentation: 'segments' } },
        cards: { props: { control: 'choice', presentation: 'cards' } },
        select: { props: { control: 'select' } },
        combobox: { props: { control: 'combobox' } },
        clearedChoice: { props: { control: 'choice', clearable: true } },
        clearedSelect: { props: { control: 'select', clearable: true } },
        clearedCombobox: { props: { control: 'combobox', clearable: true } },
        busyChoice: { props: { control: 'choice', busy: true } },
        busySelect: { props: { control: 'select', busy: true } },
        busyCombobox: { props: { control: 'combobox', busy: true } },
        tagBoxes: { props: { control: 'choice', tags: true } },
        tagSelect: { props: { control: 'select', tags: true } },
        tagSearch: { props: { control: 'combobox', tags: true } },
    } as const),
    ...Case.make(ReasonForm, { reason: {} } as const),
    ...Case.make(PlaceForm, { place: {} } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { OptionsCases, MaterialForm };
