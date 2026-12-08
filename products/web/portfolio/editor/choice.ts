import { Icon } from '@rasm/web-ui/icon';
import { Predicate, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Field, RadioGroup, Select } from 'effect/ui/kit';
import { ChevronDown } from 'lucide';

// --- [MODELS] --------------------------------------------------------------------------

const ChoiceOption = Schema.Struct({
    id: Schema.String,
    label: Schema.String,
    disabled: Schema.optional(Schema.Boolean),
});

const ChoiceProps = Schema.Struct({
    label: Schema.String,
    value: Schema.String,
    options: Schema.Array(ChoiceOption),
    disabled: Schema.optional(Schema.Boolean),
});

const ChoiceMessage = UiSchema.TaggedEnum({
    ToggledOpen: { open: Schema.Boolean },
    Picked: { value: Schema.String },
});

const ChoiceEvents = UiSchema.TaggedEnum({
    Picked: { id: Schema.String },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Choice = Html.component({
    name: 'Choice',
    props: ChoiceProps,
    model: Schema.Struct({ open: Schema.Boolean }),
    message: ChoiceMessage,
    events: ChoiceEvents,
}).make({
    init: () => ({ open: false }),
    update: {
        ToggledOpen: ($, { open }) => $.evolve({ open }),
        Picked: ($, { value }) => $.evolve({ open: false }).emit(ChoiceEvents.Picked({ id: value })),
    },
    view: (h, model) => {
        const { label, value, options, disabled } = h.props;
        return options.length <= 3
            ? Field(h, {
                  props: { disabled },
                  view: (field) =>
                      RadioGroup(h, {
                          props: {
                              value,
                              disabled: field.disabled,
                              items: options.map((option) => ({ value: option.id, disabled: option.disabled })),
                          },
                          onEmit: { Picked: ({ value: next }) => ChoiceMessage.Picked({ value: next }) },
                          view: (group) =>
                              group.root(field.group(h.div.class('choice-radios'))).children(
                                  field.legend(h.span.class('field-label')).children(label),
                                  options.map((option) => group.radio({ element: h.button.class('choice-radio').key(option.id), value: option.id }).children(option.label)),
                              ),
                      }),
              })
            : Select(h, {
                  props: {
                      open: model.open,
                      value,
                      disabled,
                      items: options.map((option) => ({ value: option.id, label: option.label, disabled: option.disabled })),
                  },
                  onEmit: {
                      RequestedOpen: () => ChoiceMessage.ToggledOpen({ open: true }),
                      RequestedClose: () => ChoiceMessage.ToggledOpen({ open: false }),
                      Picked: ({ value: picked }) => (Predicate.isString(picked) ? ChoiceMessage.Picked({ value: picked }) : undefined),
                      Settled: () => undefined,
                  },
                  view: (select) =>
                      h.div
                          .class('choice-select')
                          .children(
                              select.label(h.div.class('field-label')).children(label),
                              select.trigger(h.button.class('select-trigger')).children(select.value(h.span.class('select-value')), select.icon(h.span.class('select-icon')).children(Icon(h, ChevronDown, { size: 16 }))),
                              select.mounted
                                  ? select.positioner(h.div.class('popup-positioner')).children(select.popup(h.div.class('popup-surface')).children(options.map((option) => select.item({ element: h.div.class('popup-item').key(option.id), value: option.id }).children(select.itemText(h.div).children(option.label)))))
                                  : undefined,
                          ),
              });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Choice };
