import { translate } from '@rasm/intl/translate';
import { Option, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { makeRadioGroup, makeSelect } from 'effect/ui/kit';
import { Indexed } from '#/collection/indexed';
import { FormField } from '#/form/field';
import { LocaleProvider } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

const Model = Schema.Struct({ open: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate('en', { select: ({ label }: { readonly label: string }) => `Select ${label}` }, { ar: { select: ({ label }) => `تحديد ${label}` }, fa: { select: ({ label }) => `انتخاب ${label}` } });

const SelectControl = makeSelect({ value: Schema.String });
const RadioControl = makeRadioGroup({ value: Schema.String });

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
                placeholder: Schema.optional(Schema.String),
                path: Schema.optional(FormField.Path),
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
            reads: { locale: { provider: LocaleProvider, optional: true } },
        }).make({
            init: () => ({ open: false }),
            update: { Changed: ($, { value: chosen }) => $.evolve({ open: false }).emit(ChoiceEvents.Changed({ value: chosen })), SetOpen: ($, { open }) => $.evolve({ open }) },
            view: (h, model) => {
                const { label, placeholder, control = 'radios', options, value: chosen, required } = h.props;
                const keyed = Indexed.entries(options);
                const picked = Indexed.findKey(options, equivalent, chosen);
                const controlId = h.id('control');
                const emitKey = (key: string) =>
                    Indexed.resolve(options, key).pipe(
                        Option.map((next) => ChoiceMessage.Changed({ value: next })),
                        Option.getOrUndefined,
                    );
                return FormField.Parts(h, {
                    props: { ...Struct.pick(h.props, ['label', 'description', 'path', 'disabled', 'errors']), id: control === 'select' ? controlId : undefined, filled: chosen !== null },
                    view: (field) => {
                        const notes = [field.description?.(h.p), field.error(h.div)?.children(field.errors.map((e) => h.p.key(e).children(e)))];
                        return control === 'select'
                            ? SelectControl(h, {
                                  key: 'select',
                                  props: { id: controlId, open: model.open, items: keyed.map(({ key, label: itemLabel, disabled }) => ({ value: key, label: itemLabel, disabled })), value: picked, placeholder: placeholder ?? texts(h.reads.locale).select({ label }), required, disabled: field.disabled },
                                  onEmit: { RequestedOpen: () => ChoiceMessage.SetOpen({ open: true }), RequestedClose: () => ChoiceMessage.SetOpen({ open: false }), Picked: ({ value: next }) => (typeof next === 'string' ? emitKey(next) : undefined), Highlighted: () => undefined, Settled: () => undefined },
                                  view: (s) =>
                                      field.root(h.div).children(
                                          s.label(h.div.attr('data-field-label', '')).children(label),
                                          notes,
                                          h.div.attr('data-overlay-anchor', '').children(
                                              s.trigger(field.member(h.button)).attrs({ 'data-field-control': '', 'data-field-path': field.encodedPath, 'data-choice-trigger': '' }).children(s.value(h.span), s.icon(h.span).attr('data-choice-icon', '')),
                                              s.mounted
                                                  ? s.positioner(h.div).children(
                                                        s.popup(h.div.attrs({ 'data-presence': '', 'data-surface': 'elevated' })).children(
                                                            s.list(h.div).children(
                                                                keyed.map((o) => {
                                                                    const descId = o.description === undefined ? undefined : h.id('choice-description', o.key);
                                                                    return s
                                                                        .item({ element: h.div.key(o.key).attr('aria-describedby', descId), value: o.key })
                                                                        .children(s.itemText(h.div).children(o.label), o.description === undefined ? undefined : h.span.attrs({ id: descId, 'aria-hidden': 'true', 'data-choice-description': '' }).children(o.description));
                                                                }),
                                                            ),
                                                        ),
                                                    )
                                                  : undefined,
                                          ),
                                      ),
                              })
                            : field.group(h.fieldset).children(
                                  field.legend(h.legend),
                                  notes,
                                  RadioControl(h, {
                                      key: 'radios',
                                      props: { value: picked, items: keyed.map(({ key, disabled }) => ({ value: key, disabled })), disabled: field.disabled, required, invalid: field.invalid },
                                      onEmit: { Picked: ({ value: next }) => emitKey(next) },
                                      view: (r) =>
                                          r.root(h.div.attrs({ 'data-choice': '', 'aria-label': label })).children(
                                              keyed.map((o, i) => {
                                                  const labelId = h.id('choice-label', o.key);
                                                  const descId = o.description === undefined ? undefined : h.id('choice-description', o.key);
                                                  return r
                                                      .radio({
                                                          element: field
                                                              .member(h.button)
                                                              .key(o.key)
                                                              .attrs({ 'data-choice-option': '', 'data-field-path': i === 0 ? field.encodedPath : undefined, 'aria-labelledby': labelId, 'aria-describedby': descId }),
                                                          value: o.key,
                                                      })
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
