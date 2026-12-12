import { Option, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { makeRadioGroup, makeSelect } from 'effect/ui/kit';
import { Indexed } from '#/collection/indexed';
import { Field } from '#/form/field';

// --- [MODELS] --------------------------------------------------------------------------

const SelectControl = makeSelect({ value: Schema.String });
const RadioControl = makeRadioGroup({ value: Schema.String });
const Model = Schema.Struct({ open: Schema.Boolean });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Choice = {
    of: <A, I>(value: Schema.Codec<A, I>) => {
        const equivalent = Schema.toEquivalence(value);
        const ChoiceEvents = UiSchema.TaggedEnum({ Changed: { value } });
        const ChoiceMessage = UiSchema.TaggedEnum({ Changed: { value }, SetOpen: { open: Schema.Boolean } });
        return Html.component({
            name: 'Choice',
            props: Schema.Struct({
                label: Schema.String,
                description: Schema.optional(Schema.String),
                path: Schema.optional(Field.Path),
                required: Schema.optional(Schema.Boolean),
                disabled: Schema.optional(Schema.Boolean),
                control: Schema.optional(Schema.Literals(['radios', 'select'])),
                options: Schema.NonEmptyArray(Schema.Struct({ value, label: Schema.String, description: Schema.optional(Schema.String), disabled: Schema.optional(Schema.Boolean) })),
                value: Schema.NullOr(value),
                errors: Schema.String.pipe(Schema.Array, Schema.optional),
            }),
            model: Model,
            message: ChoiceMessage,
            events: ChoiceEvents,
        }).make({
            init: () => ({ open: false }),
            update: { Changed: ($, { value: chosen }) => $.evolve({ open: false }).emit(ChoiceEvents.Changed({ value: chosen })), SetOpen: ($, { open }) => $.evolve({ open }) },
            view: (h, model) => {
                const { control = 'radios', options, value: chosen, required, disabled } = h.props;
                const keyed = Indexed.entries(options);
                const picked = Indexed.findKey(options, equivalent, chosen);
                const controlId = h.id('control');
                const emitKey = (key: string) =>
                    Indexed.resolve(options, key).pipe(
                        Option.map((next) => ChoiceMessage.Changed({ value: next })),
                        Option.getOrUndefined,
                    );
                return Field.Parts(h, {
                    props: { ...Struct.pick(h.props, ['label', 'description', 'path', 'required', 'disabled', 'errors']), id: control === 'select' ? controlId : undefined, filled: chosen !== null },
                    view: (field) => {
                        const notes = [field.description?.(h.p), field.error(h.div)?.children(field.errors.map((e) => h.p.key(e).children(e)))];
                        return control === 'select'
                            ? field.root(h.div).children(
                                  field.label(h.label),
                                  notes,
                                  SelectControl(h, {
                                      key: 'select',
                                      props: { id: controlId, open: model.open, items: keyed.map(({ key, label, disabled: d }) => ({ value: key, label, disabled: d })), value: picked, required, disabled: field.disabled },
                                      onEmit: { RequestedOpen: () => ChoiceMessage.SetOpen({ open: true }), RequestedClose: () => ChoiceMessage.SetOpen({ open: false }), Picked: ({ value: next }) => (typeof next === 'string' ? emitKey(next) : undefined), Settled: () => undefined },
                                      view: (s) =>
                                          h.div.attr('data-overlay-anchor', '').children(
                                              field.control(s.trigger(h.button)).attr('data-choice-trigger', '').children(s.value(h.span), s.icon(h.span).attr('data-choice-icon', '')),
                                              s.mounted
                                                  ? s.positioner(h.div).children(
                                                        s.popup(h.div.attr('data-surface', 'elevated')).children(
                                                            s.list(h.div).children(
                                                                keyed.map((o) => {
                                                                    const descId = o.description === undefined ? undefined : h.id('choice-description', o.key);
                                                                    return s
                                                                        .item({ element: h.div.key(o.key).attr('aria-describedby', descId), value: o.key })
                                                                        .children(s.itemText(h.div).children(o.label), o.description === undefined ? undefined : h.span.attrs({ id: descId, 'data-choice-description': '' }).children(o.description));
                                                                }),
                                                            ),
                                                        ),
                                                    )
                                                  : undefined,
                                          ),
                                  }),
                              )
                            : field.group(h.fieldset).children(
                                  field.legend(h.legend),
                                  notes,
                                  RadioControl(h, {
                                      key: 'radios',
                                      props: { value: picked, items: keyed.map(({ key, disabled: d }) => ({ value: key, disabled: d })), disabled, required, invalid: field.invalid },
                                      onEmit: { Picked: ({ value: next }) => emitKey(next) },
                                      view: (r) =>
                                          r.root(h.div.attr('data-choice', '')).children(
                                              keyed.map((o, i) => {
                                                  const labelId = h.id('choice-label', o.key);
                                                  const descId = o.description === undefined ? undefined : h.id('choice-description', o.key);
                                                  return r
                                                      .radio({ element: h.button.key(o.key).attrs({ 'data-choice-option': '', 'data-field-path': i === 0 ? field.encodedPath : undefined, 'aria-labelledby': labelId, 'aria-describedby': descId }), value: o.key })
                                                      .children(
                                                          h.span.attr('data-choice-indicator', '').children(r.indicator({ element: h.span, value: o.key })),
                                                          h.span.attrs({ id: labelId, 'data-choice-label': '' }).children(o.label),
                                                          o.description === undefined ? undefined : h.span.attrs({ id: descId, 'data-choice-description': '' }).children(o.description),
                                                      );
                                              }),
                                          ),
                                  }),
                              );
                    },
                });
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Choice };
