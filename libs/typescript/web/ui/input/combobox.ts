import { translate } from '@rasm/intl/translate';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Schema, Struct, UndefinedOr } from 'effect';
import { UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Autocomplete, AutocompleteProps, Combobox, ComboboxItem, ComboboxProps } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { InputField } from '#/input/field';
import { joinSlots } from '#/input/join-slots';
import { OptionSelection } from '#/input/option-selection';
import { LocaleProvider, type Localized } from '#/localization';
import { popup } from '#/popup';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { create: (text: string) => `Create “${text}”`, remove: (label: string) => `Remove ${label}`, removed: 'removed' },
    { ar: { create: (text) => `إنشاء «${text}»`, remove: (label) => `إزالة ${label}`, removed: 'أُزيل' }, fa: { create: (text) => `ساختن «${text}»`, remove: (label) => `برداشتن ${label}`, removed: 'برداشته شد' } },
);

const NEW_OPTION = '';

// --- [TYPES] ---------------------------------------------------------------------------

type ComboboxInput<Value, Msg, R> = OptionSelection<Value, Msg, R> & {
    readonly allowsCustomValue?: false | undefined;
    readonly placeholder?: string | undefined;
    readonly creatable?: ((text: string) => Msg) | undefined;
    readonly onSearch?: ((text: string) => Msg) | undefined;
    readonly onHighlight?: ((value: Value | null) => Msg) | undefined;
};

type AutocompleteInput<Msg, R> = OptionSelection<string, Msg, R> & { readonly allowsCustomValue: true; readonly multiple?: false | undefined; readonly placeholder?: string | undefined; readonly autocomplete?: 'list' | 'both' | undefined; readonly onSearch?: ((text: string) => Msg) | undefined };

const Item = Schema.Struct({ ...ComboboxItem.fields, keywords: Schema.String.pipe(Schema.Array, Schema.optional) });

const Created = UiSchema.TaggedEnum({ Created: { text: Schema.String } });

const SearchedEvents = Schema.Union([Combobox.events, Created]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const rank = SearchMatcher.default.rank({ fields: { label: { value: ({ label }: typeof Item.Type) => label }, keywords: { value: ({ keywords = [] }: typeof Item.Type) => keywords, weight: 0.5 } } });

const search = (items: readonly (typeof Item.Type)[], query: string) => (query === '' ? items : rank(items, query).map(Struct.get('item')));

const ComboboxPopup = popup(Combobox, Schema.Struct({ ...Struct.omit(ComboboxProps.fields, ['open']), ...popup.fields }));

const Suggested = decorate(popup(Autocomplete, Schema.Struct({ ...Struct.omit(AutocompleteProps.fields, ['open']), ...popup.fields })));

const Searched = decorate(
    Html.component({
        name: 'Combobox',
        props: Schema.Struct({ ...Struct.omit(ComboboxProps.fields, ['open', 'inputValue', 'items', 'filteredItems']), ...popup.fields, items: Schema.Array(Item), loadedItems: Schema.Array(Item), selectedLabel: Schema.String, creatable: Schema.Boolean }),
        model: Schema.Struct({ text: Schema.NullOr(Schema.String) }),
        message: Combobox.events,
        events: SearchedEvents,
        reads: { locale: { provider: LocaleProvider, optional: true } },
        restore: false,
    }).make({
        init: () => ({ text: null }),
        update: ($, event) => {
            const { text } = $.model;
            const isNewOption = event._tag === 'Picked' && Array.ensure(event.value).includes(NEW_OPTION);
            const isClosed = event._tag === 'Settled' && !event.open;
            const next = event._tag === 'RequestedInputValue' ? event.inputValue : text;
            return $.evolve({ text: isClosed ? null : next }).emit(isNewOption ? Created.Created({ text: (text ?? '').trim() }) : event);
        },
        parts: (p, { text }) => {
            const { selectedLabel, filter, creatable, items, loadedItems, ...props } = p.props;
            const inputValue = text ?? selectedLabel;
            const query = inputValue.trim();
            const matchingItems = filter === 'none' ? loadedItems : search(items, query);
            const isNew = creatable && query !== '' && !items.some(({ label }) => label.toLocaleLowerCase() === query.toLocaleLowerCase());
            const newItems = isNew ? [{ value: NEW_OPTION, label: query }] : [];
            return p.child(ComboboxPopup, { props: { ...props, items: [...items, ...newItems], filteredItems: [...matchingItems, ...newItems], inputValue }, onEmit: (event) => event, parts: (parts) => ({ ...parts, query }) });
        },
    }),
);

const drawAutocomplete = <Msg, R>(h: Localized<Msg>, input: AutocompleteInput<Msg, R>, filter: 'none' | undefined) => {
    const { key, value, placeholder, autocomplete = 'list', onSearch, onUpdate, onCommit } = input;
    const text = value ?? '';
    const selection = OptionSelection<string, Msg, R>(h, { ...input, value: text === '' ? null : text });
    return Suggested(h, {
        ...(key !== undefined && { key }),
        props: { ...selection.states, value: text, items: selection.toItems(selection.rows), mode: autocomplete, autoHighlight: autocomplete === 'both', filter, locale: h.reads.locale?.baseName, openOnInputClick: true },
        onEmit: (event) => (event._tag === 'Updated' ? (onSearch ?? onUpdate)?.(event.value) : undefined),
        view: (combobox) =>
            InputField(h, { ...input, labelElement: 'label', filled: text !== '', onBlur: value === null ? undefined : onCommit?.(value) }, (field, styleOptions) =>
                h.div
                    .class('part-choice')
                    .children(
                        decorate(combobox.inputGroup(h.div), 'inputGroup', styleOptions).children(combobox.input(field.control(h.input.attr('type', 'text'))).attr('placeholder', placeholder), selection.clearButton),
                        combobox.mounted
                            ? combobox
                                  .positioner(h.div)
                                  .children(
                                      combobox
                                          .popup(h.div)
                                          .children(
                                              combobox.status(h.div).children(selection.describeStatus(combobox.items.length)),
                                              combobox.list(h.div).children(combobox.items.map(({ value: id }) => UndefinedOr.map(selection.rowsById.get(id), (row) => ListItem(h, row, combobox.item({ element: h.div, value: id }))))),
                                          ),
                                  )
                            : undefined,
                    ),
            ),
    });
};

const drawCombobox = <Value, Msg, R>(h: Localized<Msg>, input: ComboboxInput<Value, Msg, R>, filter: 'none' | undefined) => {
    const { key, multiple = false, placeholder, creatable, onSearch, onHighlight } = input;
    const selection = OptionSelection<Value, Msg, R>(h, input);
    const { rowsById, selectedRows } = selection;
    const text = texts(h.reads.locale);
    return Searched(h, {
        ...(key !== undefined && { key }),
        props: {
            ...selection.states,
            items: selection.toItems(rowsById.values()),
            loadedItems: selection.toItems(selection.rows),
            value: selection.value,
            multiple,
            selectedLabel: multiple ? '' : (selectedRows[0]?.label ?? ''),
            filter,
            creatable: creatable !== undefined,
            autoHighlight: true,
            removedLabel: text.removed,
            dismissLabel: LocaleProvider.text(h.reads.locale).close,
        },
        onEmit: {
            Created: ({ text: label }) => creatable?.(label),
            RequestedInputValue: ({ inputValue, reason }) => (reason === 'input-change' || reason === 'input-clear' ? onSearch?.(inputValue) : undefined),
            Picked: ({ value }) => selection.select(value),
            Highlighted: ({ value }) => onHighlight?.(rowsById.get(value ?? '')?.value ?? null),
            RequestedOpen: () => undefined,
            RequestedClose: () => undefined,
            Settled: () => undefined,
        },
        view: (combobox) =>
            InputField(h, { ...input, labelElement: 'label', filled: selectedRows.length > 0 }, (field, styleOptions) => {
                const control = combobox.input(field.control(h.input.attr('type', 'text'))).attr('placeholder', selectedRows.length === 0 || !multiple ? placeholder : undefined);
                const chip = ({ id, label, leading, disabled = false }: (typeof selectedRows)[number]) =>
                    decorate(combobox.chip({ element: h.div, value: id }), 'badge').children(leading, h.span(label), disabled === false ? combobox.chipRemove({ element: h.button.attr('aria-label', text.remove(label)), value: id }).children(h.span.attrs({ class: 'part-cross', 'aria-hidden': 'true' })) : undefined);
                const visibleIds = combobox.items.map(({ value }) => value).filter((id) => id !== NEW_OPTION);
                return h.div.class('part-choice').children(
                    decorate(combobox.inputGroup(h.div), 'inputGroup', styleOptions).children(multiple ? combobox.chips(h.div).children(selectedRows.map(chip), control) : control, selection.clearButton),
                    combobox.mounted
                        ? combobox.positioner(h.div).children(
                              combobox.popup(h.div).children(
                                  h.div.class('part-status-row').children(combobox.status(h.div).children(selection.describeStatus(visibleIds.length)), combobox.query === '' ? undefined : selection.drawSelectAll(visibleIds)),
                                  combobox.list(h.div).children(
                                      combobox.groups.flatMap(({ key: group, items }) => {
                                          const groupOptions = items.map(({ value }) =>
                                              value === NEW_OPTION
                                                  ? combobox.item({ element: h.div, value }).class('part-item').children(text.create(combobox.query))
                                                  : UndefinedOr.map(rowsById.get(value), (row) => ListItem(h, { ...row, trailing: joinSlots(h, row.trailing, combobox.itemIndicator({ element: h.span, value })) }, combobox.item({ element: h.div, value }))),
                                          );
                                          return group === undefined ? groupOptions : combobox.group({ element: h.div.key(group), group }).children(combobox.groupLabel({ element: h.div, group }).children(group), groupOptions);
                                      }),
                                  ),
                              ),
                          )
                        : undefined,
                );
            }),
    });
};

function InputCombobox<Msg, R = never>(h: Localized<Msg>, input: AutocompleteInput<Msg, R>): View.Child<Msg, R>;
function InputCombobox<Value, Msg, R = never>(h: Localized<Msg>, input: ComboboxInput<Value, Msg, R>): View.Child<Msg, R>;
function InputCombobox<Value, Msg, R>(h: Localized<Msg>, input: ComboboxInput<Value, Msg, R> | AutocompleteInput<Msg, R>): View.Child<Msg, R> {
    const filter = input.onSearch === undefined ? undefined : 'none';
    return input.allowsCustomValue === true ? drawAutocomplete(h, input, filter) : drawCombobox(h, input, filter);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputCombobox };
