import { Array, Option, Record, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Field } from '#/form/field';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Choice = {
    of: <A, I>(value: Schema.Codec<A, I>) => {
        const equivalent = Schema.toEquivalence(value);
        const ChoiceEvents = UiSchema.TaggedEnum({ Changed: { value } });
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
            model: Schema.Null,
            message: ChoiceEvents,
            events: ChoiceEvents,
        }).make({
            init: () => null,
            update: ($, message) => $.emit(message),
            view: (h) => {
                const { control = 'radios', options, value: chosen } = h.props;
                const name = h.id('options');
                const keyed = options.map((option, index) => ({ ...option, key: `${index}` }));
                const byKey = Record.fromIterableWith(keyed, (option) => [option.key, option.value]);
                const picked = Option.fromNullOr(chosen).pipe(
                    Option.flatMap((current) => Array.findFirst(keyed, (option) => equivalent(option.value, current))),
                    Option.map(({ key }) => key),
                );
                const changed = (key: string) =>
                    Record.get(byKey, key).pipe(
                        Option.map((next) => ChoiceEvents.Changed({ value: next })),
                        Option.getOrUndefined,
                    );
                return Field.Parts(h, {
                    props: { ...Struct.pick(h.props, ['label', 'description', 'path', 'required', 'disabled', 'errors']), filled: chosen !== null },
                    view: (field) => {
                        const notes = [field.description?.(h.p), field.error(h.div)?.children(field.errors.map((error) => h.p.key(error).children(error)))];
                        return control === 'select'
                            ? field.root(h.div).children(
                                  field.label(h.label),
                                  notes,
                                  field
                                      .control(h.select)
                                      .value(Option.getOrElse(picked, () => ''))
                                      .on('change', ({ value: key }) => changed(key))
                                      .children(
                                          Option.isNone(picked) ? h.option.key('unpicked').attrs({ value: '', disabled: '', hidden: '' }) : undefined,
                                          keyed.map((option) =>
                                              h.option
                                                  .key(option.key)
                                                  .attrs({ value: option.key, disabled: option.disabled === true ? '' : undefined })
                                                  .children(option.label),
                                          ),
                                      ),
                              )
                            : field.group(h.fieldset).children(
                                  field.legend(h.legend),
                                  notes,
                                  h.div.attr('data-choice', '').children(
                                      keyed.map((option, index) => {
                                          const descriptionId = option.description === undefined ? undefined : h.id('choice-description', option.key);
                                          return h.label
                                              .key(option.key)
                                              .attr('data-choice-option', '')
                                              .children(
                                                  field
                                                      .member(h.input)
                                                      .attrs({ type: 'radio', name, value: option.key, 'data-field-path': index === 0 ? field.encodedPath : undefined, 'aria-describedby': descriptionId })
                                                      .disabled(option.disabled === true)
                                                      .checked(Option.contains(picked, option.key))
                                                      .on('change', ({ value: key }) => changed(key)),
                                                  h.span.attr('data-choice-label', '').children(option.label),
                                                  option.description === undefined ? undefined : h.span.attrs({ id: descriptionId, 'data-choice-description': '' }).children(option.description),
                                              );
                                      }),
                                  ),
                              );
                    },
                });
            },
        });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Choice };
