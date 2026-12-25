import { translate } from '@rasm/intl/translate';
import { Array, Schema, Struct } from 'effect';
import type { View } from 'effect/ui';
import { Select, SelectProps } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { InputField } from '#/input/field';
import { joinSlots } from '#/input/join-slots';
import { OptionSelection } from '#/input/option-selection';
import type { Localized } from '#/localization';
import { popup } from '#/popup';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate('en', { select: (label: string) => `Select ${label}` }, { ar: { select: (label) => `تحديد ${label}` }, fa: { select: (label) => `انتخاب ${label}` } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const SelectPopup = decorate(popup(Select, Schema.Struct({ ...Struct.omit(SelectProps.fields, ['open']), ...popup.fields })));

const InputSelect = <Value, Msg, R = never>(h: Localized<Msg>, input: OptionSelection<Value, Msg, R> & { readonly placeholder?: string | undefined; readonly onHighlight?: ((value: Value | null) => Msg) | undefined }): View.Child<Msg, R> => {
    const { key, multiple = false, placeholder = texts(h.reads.locale).select(input.label), onHighlight } = input;
    const selection = OptionSelection<Value, Msg, R>(h, input);
    const { rowsById, selectedRows, states, value } = selection;
    const rows = [...rowsById.values()];
    const [selectedRow] = multiple ? [] : selectedRows;
    return SelectPopup(h, {
        ...(key !== undefined && { key }),
        props: { ...states, items: selection.toItems(rows), value, multiple, placeholder },
        onEmit: { Picked: ({ value: picked }) => selection.select(picked), Highlighted: ({ value: id }) => onHighlight?.(rowsById.get(id ?? '')?.value ?? null), RequestedOpen: () => undefined, RequestedClose: () => undefined, Settled: () => undefined },
        view: (select) =>
            InputField(h, { ...input, labelElement: (element) => select.label(element), filled: selectedRows.length > 0 }, (field, styleOptions) =>
                field.focusWithin(h.div.class('part-choice')).children(
                    decorate(select.trigger(field.member(h.button.on('keydown', selection.clearOnKey, { preventDefault: true }))), 'inputGroup', styleOptions).children(selectedRow?.leading === undefined ? select.value(h.span) : select.value(h.span).children(selectedRow.leading, selectedRow.label), select.icon(h.span)),
                    selection.clearButton,
                    select.mounted
                        ? select.positioner(h.div).children(
                              select.popup(h.div).children(
                                  selection.loadStatus,
                                  select.list(h.div).children(
                                      Array.match(rows, { onEmpty: () => [], onNonEmpty: (listed) => Array.groupWith(listed, (left, right) => left.group === right.group) }).flatMap((group) => {
                                          const [{ group: label }] = group;
                                          const items = group.map((row) => ListItem(h, { ...row, trailing: joinSlots(h, row.trailing, select.itemIndicator({ element: h.span, value: row.id })) }, select.item({ element: h.div, value: row.id }), select.itemText(h.div)));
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
