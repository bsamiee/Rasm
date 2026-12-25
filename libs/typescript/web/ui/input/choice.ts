import { Array, Effect, Stream } from 'effect';
import { Mount, type View } from 'effect/ui';
import { Checkbox, CheckboxGroup, Input, RadioGroup } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { InputField } from '#/input/field';
import { joinSlots } from '#/input/join-slots';
import { OptionSelection } from '#/input/option-selection';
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
    input: OptionSelection<Value, Msg, R> & { readonly presentation?: 'list' | 'segments' | 'cards' | undefined; readonly keys?: keyof typeof shortcuts | undefined; readonly other?: { readonly label: string; readonly parse: (text: string) => Value } | undefined },
): View.Child<Msg, R> => {
    const { presentation = 'list', keys, other } = input;
    const selection = OptionSelection<Value, Msg, R>(h, input);
    const { selectedRows, states } = selection;
    const listedIds = new Set(selection.rows.map(({ id }) => id));
    const customRow = other !== undefined && selection.isLoaded ? selectedRows.find(({ id }) => !listedIds.has(id)) : undefined;
    const customId = `${[...listedIds].join('')}+`;
    const rows = [...(customRow === undefined ? selection.rowsById.values() : selection.rows), ...(other === undefined ? [] : [{ id: customId, value: other.parse(''), label: other.label }])];
    const selectedIds = customRow === undefined ? selectedRows.map(({ id }) => id) : [customId];
    const select = (picked: string | readonly string[]) => (other !== undefined && Array.ensure(picked).includes(customId) ? selection.commit([other.parse('')]) : selection.select(picked));
    const optionKeys = keys === undefined ? [] : shortcuts[keys];
    const describeRow = (row: (typeof rows)[number], index: number) => ({ item: { ...row, trailing: joinSlots(h, row.trailing, optionKeys[index] === undefined ? undefined : h.kbd.attr('aria-hidden', 'true').children(optionKeys[index])) }, shortcut: optionKeys[index] });
    return InputField(h, { ...input, labelElement: 'legend', filled: selectedRows.length > 0 }, (field) => {
        const attributes = { 'data-presentation': presentation };
        return h.div.class('part-choice').children(
            input.multiple === true
                ? Boxes(h, {
                      props: { value: selectedIds, disabled: states.disabled },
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
                                          props: { value: row.id, disabled: (row.disabled ?? false) !== false, readOnly: states.readOnly },
                                          view: (checkbox) => ListItem(h, { ...item, leading: joinSlots(h, presentation === 'segments' ? undefined : checkbox.indicator(h.span), row.leading) }, checkbox.root(field.member(h.button)).attr('aria-keyshortcuts', shortcut)),
                                      });
                                  }),
                              ),
                  })
                : Radios(h, {
                      props: { ...states, value: selectedIds[0] ?? null, items: selection.toItems(rows), invalid: field.invalid },
                      onEmit: ({ value }) => select(value),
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
            other === undefined || customRow === undefined ? undefined : Input(h, { element: decorate(h.input.key('other'), 'inputGroup').attrs({ 'aria-label': other.label, type: 'text' }), props: { value: customRow.label, disabled: states.disabled }, onUpdate: ({ value }) => selection.commit([other.parse(value)]) }),
            selection.clearButton,
            selection.loadStatus,
        );
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputChoice };
