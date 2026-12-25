import { translate } from '@rasm/intl/translate';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Match, Option, Predicate, Schema, Struct } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Autocomplete, AutocompleteProps, Combobox, ComboboxItem, ComboboxProps } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { InputField } from '#/input/field';
import { joinSlots } from '#/input/join-slots';
import { type OptionInput, type Options, OptionSelection } from '#/input/option-selection';
import { LocaleProvider, type Localized } from '#/localization';
import { popup } from '#/popup';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { create: (text: string) => `Create “${text}”`, remove: (label: string) => `Remove ${label}`, removed: 'removed', loading: 'Loading', failed: 'The options could not be loaded' },
    {
        ar: { create: (text) => `إنشاء «${text}»`, remove: (label) => `إزالة ${label}`, removed: 'أُزيل', loading: 'جارٍ التحميل', failed: 'تعذّر تحميل الخيارات' },
        fa: { create: (text) => `ساختن «${text}»`, remove: (label) => `برداشتن ${label}`, removed: 'برداشته شد', loading: 'در حال بارگذاری', failed: 'گزینه‌ها بارگذاری نشدند' },
    },
);

const NEW_OPTION = '';

// --- [TYPES] ---------------------------------------------------------------------------

interface OptionSearch<Value, Msg, R> {
    readonly result: AsyncResult.AsyncResult<Options<Value, Msg, R>, unknown>;
    readonly onSearch: (text: string) => Msg;
}

interface ComboboxOptions<Value, Msg, R> {
    readonly allowsCustomValue?: false | undefined;
    readonly options: Options<Value, Msg, R> | OptionSearch<Value, Msg, R>;
    readonly selectedOptions?: Options<Value, Msg, R> | undefined;
    readonly placeholder?: string | undefined;
    readonly creatable?: ((text: string) => Msg) | undefined;
    readonly onHighlight?: ((value: Value | null) => Msg) | undefined;
}

type SuggestedInput<Msg, R> = InputField<string, Msg, R> & { readonly allowsCustomValue: true; readonly options: Options<string, Msg, R> | OptionSearch<string, Msg, R>; readonly placeholder?: string | undefined; readonly autocomplete?: 'list' | 'both' | undefined };

const Item = Schema.Struct({ ...ComboboxItem.fields, keywords: Schema.String.pipe(Schema.Array, Schema.optional) });

const Created = UiSchema.TaggedEnum({ Created: { text: Schema.String } });

const SearchedEvents = Schema.Union([Combobox.events, Created]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const rank = SearchMatcher.default.rank({ fields: { label: { value: ({ label }: typeof Item.Type) => label }, keywords: { value: ({ keywords = [] }: typeof Item.Type) => keywords, weight: 0.5 } } });

const ComboboxPopup = popup(Combobox, Schema.Struct({ ...Struct.omit(ComboboxProps.fields, ['open']), ...popup.fields }));

const Suggested = decorate(popup(Autocomplete, Schema.Struct({ ...Struct.omit(AutocompleteProps.fields, ['open']), ...popup.fields })));

const Searched = decorate(
    Html.component({
        name: 'Combobox',
        props: Schema.Struct({ ...Struct.omit(ComboboxProps.fields, ['open', 'inputValue', 'items', 'filter', 'filteredItems']), ...popup.fields, items: Schema.Array(Item), selectedLabel: Schema.String, remote: Schema.Boolean, creatable: Schema.Boolean }),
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
            const { selectedLabel, remote, creatable, items, ...props } = p.props;
            const inputValue = text ?? selectedLabel;
            const query = inputValue.trim();
            const matchingItems = remote || query === '' ? items : rank(items, query).map(Struct.get('item'));
            const isNew = creatable && query !== '' && !items.some(({ label }) => label.toLocaleLowerCase() === query.toLocaleLowerCase());
            const newItems = isNew ? [{ value: NEW_OPTION, label: query }] : [];
            return p.child(ComboboxPopup, { props: { ...props, items: [...items, ...newItems], filteredItems: [...matchingItems, ...newItems], inputValue }, onEmit: (event) => event, parts: (parts) => ({ ...parts, query }) });
        },
    }),
);

const isSearch = <Value, Msg, R>(options: Options<Value, Msg, R> | OptionSearch<Value, Msg, R>): options is OptionSearch<Value, Msg, R> => Predicate.hasProperty(options, 'result') && AsyncResult.isAsyncResult(options.result);

const readOptions = <Value, Msg, R>(options: Options<Value, Msg, R> | OptionSearch<Value, Msg, R>) => {
    const empty: Options<Value, Msg, R> = [];
    return isSearch(options) ? { available: Option.getOrElse(AsyncResult.value(options.result), () => empty), search: options } : { available: options, search: undefined };
};

const describeStatus = (locale: Intl.Locale | undefined, result: AsyncResult.AsyncResult<unknown, unknown> | undefined, count: number) => {
    const text = texts(locale);
    const commonText = LocaleProvider.text(locale);
    const summary = count === 0 ? commonText.noResults : commonText.results(count);
    return Match.value(result).pipe(
        Match.when(Match.undefined, () => summary),
        Match.when(AsyncResult.isWaiting, () => text.loading),
        Match.when(AsyncResult.isFailure, () => text.failed),
        Match.orElse(() => summary),
    );
};

const drawAutocomplete = <Msg, R>(h: Localized<Msg>, { allowsCustomValue: _allowsCustomValue, options, placeholder, autocomplete = 'list', value, onUpdate, onCommit, onClear, key, size, tone, variant, density, scheme, ...frame }: SuggestedInput<Msg, R>) => {
    const { available, search } = readOptions(options);
    const selection = new OptionSelection<string, Msg, R>({ label: frame.label, disabled: frame.disabled, busy: frame.busy, value: value === '' ? null : value, onClear }, available, h.reads.locale);
    const text = value ?? '';
    return Suggested(h, {
        ...(key !== undefined && { key }),
        props: { value: text, items: selection.items, mode: autocomplete, autoHighlight: autocomplete === 'both', filter: search === undefined ? 'contains' : 'none', locale: h.reads.locale?.baseName, disabled: (frame.disabled ?? false) !== false, readOnly: frame.busy, required: frame.required, openOnInputClick: true },
        onEmit: (event) => (event._tag === 'Updated' ? (search?.onSearch(event.value) ?? onUpdate?.(event.value)) : undefined),
        view: (field) =>
            InputField(h, { ...frame, labelElement: 'label', filled: text !== '', onBlur: value === null ? undefined : onCommit?.(value) }, (parts) =>
                h.div
                    .attr('part', 'choice')
                    .children(
                        decorate(field.inputGroup(h.div), 'inputGroup', { size, tone, variant, density, scheme }).children(field.input(parts.control(h.input.attr('type', 'text'))).attr('placeholder', placeholder), selection.drawClearButton(h)),
                        field.mounted
                            ? field
                                  .positioner(h.div)
                                  .children(
                                      field
                                          .popup(h.div)
                                          .children(
                                              field.status(h.div).children(describeStatus(h.reads.locale, search?.result, field.items.length)),
                                              field.list(h.div).children(field.items.flatMap(({ value: id }) => Array.fromOption(selection.get(id)).map((row) => ListItem(h, row, field.item({ element: h.div, value: id }))))),
                                          ),
                                  )
                            : undefined,
                    ),
            ),
    });
};

const drawCombobox = <Value, Msg, R>(h: Localized<Msg>, input: OptionInput<Value, Msg, R> & ComboboxOptions<Value, Msg, R>) => {
    const { allowsCustomValue: _allowsCustomValue, options, selectedOptions, placeholder, creatable, onHighlight, key, value: _value, onUpdate: _onUpdate, onCommit: _onCommit, onClear: _onClear, multiple, size, tone, variant, density, scheme, ...frame } = input;
    const { available, search } = readOptions(options);
    const selection = new OptionSelection(input, available, h.reads.locale, selectedOptions);
    const { selectedRows, selectedIds, rows } = selection;
    const text = texts(h.reads.locale);
    const isMultiple = multiple === true;
    const items = [...rows, ...selectedRows.filter(({ id }) => !rows.some((row) => row.id === id))].map(({ id, label, group, keywords, disabled = false }) => ({ value: id, label, group, keywords, disabled: disabled !== false }));
    const notifySearch = (event: typeof SearchedEvents.Type) => (event._tag === 'RequestedInputValue' && ['input-change', 'input-clear'].includes(event.reason) ? search?.onSearch(event.inputValue) : undefined);
    return Searched(h, {
        ...(key !== undefined && { key }),
        props: {
            items,
            value: isMultiple ? selectedIds : (selectedIds[0] ?? null),
            multiple: isMultiple,
            selectedLabel: isMultiple ? '' : (selectedRows[0]?.label ?? ''),
            remote: search !== undefined,
            creatable: creatable !== undefined,
            autoHighlight: true,
            disabled: (frame.disabled ?? false) !== false,
            readOnly: frame.busy,
            required: frame.required,
            removedLabel: text.removed,
            dismissLabel: LocaleProvider.text(h.reads.locale).close,
        },
        onEmit: (event) => (event._tag === 'Created' ? creatable?.(event.text) : (notifySearch(event) ?? selection.respond(event, onHighlight))),
        view: (combobox) =>
            InputField(h, { ...frame, labelElement: 'label', filled: selectedRows.length > 0 }, (field) => {
                const control = combobox.input(field.control(h.input.attr('type', 'text'))).attr('placeholder', selectedRows.length === 0 || !isMultiple ? placeholder : undefined);
                const chip = ({ id, label, leading, disabled = false }: (typeof selectedRows)[number]) =>
                    decorate(combobox.chip({ element: h.div, value: id }), 'badge').children(leading, h.span(label), disabled === false ? combobox.chipRemove({ element: h.button.attr('aria-label', text.remove(label)), value: id }).children(h.span.attrs({ part: 'cross', 'aria-hidden': 'true' })) : undefined);
                const visibleIds = combobox.items.map(({ value }) => value).filter((id) => id !== NEW_OPTION);
                return h.div.attr('part', 'choice').children(
                    decorate(combobox.inputGroup(h.div), 'inputGroup', { size, tone, variant, density, scheme }).children(isMultiple ? combobox.chips(h.div).children(selectedRows.map(chip), control) : control, selection.drawClearButton(h)),
                    combobox.mounted
                        ? combobox.positioner(h.div).children(
                              combobox.popup(h.div).children(
                                  h.div.attr('part', 'status-row').children(combobox.status(h.div).children(describeStatus(h.reads.locale, search?.result, visibleIds.length)), combobox.query === '' ? undefined : selection.drawSelectAll(h, visibleIds)),
                                  combobox.list(h.div).children(
                                      combobox.groups.flatMap(({ key: group, items: groupItems }) => {
                                          const groupOptions = groupItems.map(({ value }) =>
                                              value === NEW_OPTION
                                                  ? combobox.item({ element: h.div, value }).attr('part', 'item').children(text.create(combobox.query))
                                                  : Option.match(selection.get(value), { onNone: () => undefined, onSome: (row) => ListItem(h, { ...row, trailing: joinSlots(h, row.trailing, combobox.itemIndicator({ element: h.span, value })) }, combobox.item({ element: h.div, value })) }),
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

function InputCombobox<Msg, R = never>(h: Localized<Msg>, input: SuggestedInput<Msg, R>): View.Child<Msg, R>;
function InputCombobox<Value, Msg, R = never>(h: Localized<Msg>, input: OptionInput<Value, Msg, R> & ComboboxOptions<Value, Msg, R>): View.Child<Msg, R>;
function InputCombobox<Value, Msg, R>(h: Localized<Msg>, input: (OptionInput<Value, Msg, R> & ComboboxOptions<Value, Msg, R>) | SuggestedInput<Msg, R>): View.Child<Msg, R> {
    return input.allowsCustomValue === true ? drawAutocomplete(h, input) : drawCombobox(h, input);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputCombobox, type OptionSearch };
