import { translate } from '@rasm/intl/translate';
import { Schema, Struct } from 'effect';
import type { View } from 'effect/ui';
import { Select, SelectProps } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { InputField } from '#/input/field';
import { joinSlots } from '#/input/join-slots';
import { type OptionInput, type Options, OptionSelection } from '#/input/option-selection';
import type { Localized } from '#/localization';
import { popup } from '#/popup';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate('en', { select: (label: string) => `Select ${label}` }, { ar: { select: (label) => `تحديد ${label}` }, fa: { select: (label) => `انتخاب ${label}` } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const SelectPopup = decorate(popup(Select, Schema.Struct({ ...Struct.omit(SelectProps.fields, ['open']), ...popup.fields })));

const InputSelect = <Value, Msg, R = never>(h: Localized<Msg>, input: OptionInput<Value, Msg, R> & { readonly options: Options<Value, Msg, R>; readonly placeholder?: string | undefined; readonly onHighlight?: ((value: Value | null) => Msg) | undefined }): View.Child<Msg, R> => {
    const { options, placeholder, onHighlight, key, value: _value, onUpdate: _onUpdate, onCommit: _onCommit, onClear: _onClear, multiple, size, tone, variant, density, scheme, ...frame } = input;
    const selection = new OptionSelection(input, options, h.reads.locale);
    const { selectedRows, selectedIds, groups } = selection;
    const disabled = (frame.disabled ?? false) !== false;
    const leading = multiple === true ? undefined : selectedRows[0]?.leading;
    return SelectPopup(h, {
        ...(key !== undefined && { key }),
        props: { items: selection.items, value: multiple === true ? selectedIds : (selectedIds[0] ?? null), multiple: multiple === true, placeholder: placeholder ?? texts(h.reads.locale).select(frame.label), disabled, readOnly: frame.busy, required: frame.required },
        onEmit: (event) => selection.respond(event, onHighlight),
        view: (select) =>
            InputField(h, { ...frame, labelElement: (element) => select.label(element), filled: selectedRows.length > 0 }, (field) =>
                field.focusWithin(h.div.attr('part', 'choice')).children(
                    decorate(select.trigger(field.member(h.button.on('keydown', selection.clearOnKey, { preventDefault: true }))), 'inputGroup', { size, tone, variant, density, scheme }).children(
                        leading === undefined ? select.value(h.span) : select.value(h.span).children(leading, selectedRows[0]?.label),
                        select.icon(h.span),
                    ),
                    selection.drawClearButton(h),
                    select.mounted
                        ? select.positioner(h.div).children(
                              select.popup(h.div).children(
                                  select.list(h.div).children(
                                      groups.flatMap(({ label, rows }) => {
                                          const items = rows.map((row) => ListItem(h, { ...row, trailing: joinSlots(h, row.trailing, select.itemIndicator({ element: h.span, value: row.id })) }, select.item({ element: h.div, value: row.id }), select.itemText(h.div)));
                                          return label === undefined ? items : select.group({ element: h.div.key(label), group: label }).children(select.groupLabel({ element: h.div, group: label }).children(label), items);
                                      }),
                                  ),
                              ),
                          )
                        : undefined,
                ),
            ),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputSelect };
