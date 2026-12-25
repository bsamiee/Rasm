import { Array, Effect, Stream } from 'effect';
import { Mount, type View } from 'effect/ui';
import { Checkbox, CheckboxGroup, Input, RadioGroup } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { InputField } from '#/input/field';
import { joinSlots } from '#/input/join-slots';
import { type OptionInput, type Options, OptionSelection } from '#/input/option-selection';
import type { Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const shortcuts = { digits: Array.makeBy(9, (index) => `${index + 1}`), letters: [...'ABCDEFGHIJKLMNOPQRSTUVWXYZ'] } as const;

const Radios = decorate(RadioGroup);

const Boxes = decorate(CheckboxGroup);

const Box = decorate(Checkbox);

// --- [OPERATIONS] ----------------------------------------------------------------------

const ChoiceKeys = Mount.makeStream('ChoiceKeys', { args: {} }, (node: HTMLElement) =>
    Stream.fromEventListener<KeyboardEvent>(node, 'keydown').pipe(
        Stream.filter(({ altKey, ctrlKey, metaKey, isComposing, target }) => !(altKey || ctrlKey || metaKey || isComposing || target instanceof HTMLInputElement)),
        Stream.tap(({ key }) =>
            Effect.sync(() =>
                node.querySelectorAll<HTMLElement>(`[aria-keyshortcuts="${CSS.escape(key.toUpperCase())}"]`).forEach((option) => {
                    option.focus();
                    option.click();
                }),
            ),
        ),
        Stream.drain,
    ),
);

const InputChoice = <Value, Msg, R = never>(
    h: Localized<Msg>,
    input: OptionInput<Value, Msg, R> & { readonly options: Options<Value, Msg, R>; readonly presentation?: 'list' | 'segments' | 'cards' | undefined; readonly keys?: keyof typeof shortcuts | undefined; readonly other?: { readonly label: string; readonly parse: (text: string) => Value } | undefined },
): View.Child<Msg, R> => {
    const { options, presentation = 'list', keys, other, value: _value, onUpdate: _onUpdate, onCommit: _onCommit, onClear: _onClear, multiple, ...frame } = input;
    const selection = new OptionSelection(input, options, h.reads.locale);
    const customRow = selection.selectedRows.find(({ id }) => !selection.rows.some((row) => row.id === id));
    const customId = `${selection.rows.map(({ id }) => id).join('')}+`;
    const rows = [...selection.rows, ...(other === undefined ? [] : [{ id: customId, value: other.parse(''), label: other.label }])];
    const selectedIds = other !== undefined && customRow !== undefined ? [customId] : selection.selectedIds;
    const select = (ids: readonly string[]) => (other !== undefined && ids.includes(customId) ? selection.commit([other.parse('')]) : selection.select(ids));
    const disabled = (frame.disabled ?? false) !== false;
    const optionKeys = keys === undefined ? [] : shortcuts[keys];
    const describeRow = (row: (typeof rows)[number], index: number) => ({ item: { ...row, trailing: joinSlots(h, row.trailing, optionKeys[index] === undefined ? undefined : h.kbd.attr('aria-hidden', 'true').children(optionKeys[index])) }, shortcut: optionKeys[index] });
    return InputField(h, { ...frame, labelElement: 'legend', filled: selection.selectedRows.length > 0 }, (field) => {
        const attributes = { 'data-presentation': presentation };
        return h.div.attr('part', 'choice').children(
            multiple === true
                ? Boxes(h, {
                      props: { value: selectedIds, disabled },
                      onEmit: ({ value }) => select(value),
                      view: (group) =>
                          group
                              .root(field.group(h.div))
                              .attrs(attributes)
                              .onMount(ChoiceKeys())
                              .children(
                                  rows.map((row, index) => {
                                      const { item, shortcut } = describeRow(row, index);
                                      return Box(h, {
                                          key: row.id,
                                          props: { value: row.id, disabled: row.disabled !== undefined && row.disabled !== false, readOnly: frame.busy },
                                          view: (checkbox) => ListItem(h, { ...item, leading: joinSlots(h, presentation === 'segments' ? undefined : checkbox.indicator(h.span), row.leading) }, checkbox.root(field.member(h.button)).attr('aria-keyshortcuts', shortcut)),
                                      });
                                  }),
                              ),
                  })
                : Radios(h, {
                      props: { value: selectedIds[0] ?? null, items: rows.map(({ id, disabled: rowDisabled = false }) => ({ value: id, disabled: rowDisabled !== false })), disabled, readOnly: frame.busy, required: frame.required, invalid: field.invalid },
                      onEmit: ({ value }) => select([value]),
                      view: (group) =>
                          group
                              .root(field.group(h.div.on('keydown', selection.clearOnKey, { preventDefault: true })))
                              .attrs(attributes)
                              .onMount(ChoiceKeys())
                              .children(
                                  rows.map((row, index) => {
                                      const { item, shortcut } = describeRow(row, index);
                                      return ListItem(
                                          h,
                                          { ...item, leading: joinSlots(h, presentation === 'segments' ? undefined : group.indicator({ element: h.span, value: row.id, keepMounted: true }), row.leading) },
                                          group.radio({ element: field.member(h.button), value: row.id }).attr('aria-keyshortcuts', shortcut),
                                      );
                                  }),
                              ),
                  }),
            other === undefined || customRow === undefined ? undefined : Input(h, { element: decorate(h.input.key('other'), 'inputGroup').attrs({ 'aria-label': other.label, type: 'text' }), props: { value: customRow.label, disabled }, onUpdate: ({ value }) => selection.commit([other.parse(value)]) }),
            selection.drawClearButton(h),
        );
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputChoice };
