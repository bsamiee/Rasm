import { Array, Effect, Equal, Formatter, flow, Option, Predicate, Schema, String } from 'effect';
import { Command, Component, Renderer, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Input, Field as KitField } from 'effect/ui/kit';

// --- [MODELS] --------------------------------------------------------------------------

const Path = Schema.Array(Schema.PropertyKey);

const Located = Schema.fromJsonString(Path);

const FieldEvents = UiSchema.TaggedEnum({ Edited: { value: Schema.String }, Left: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Field = Object.assign(
    Html.component({
        name: 'FormField',
        props: Schema.Struct({
            label: Schema.String,
            description: Schema.optional(Schema.String),
            placeholder: Schema.optional(Schema.String),
            name: Schema.optional(Schema.String),
            path: Schema.optional(Path),
            type: Schema.optional(Schema.Literals(['text', 'email', 'url', 'tel', 'search', 'password', 'textarea'])),
            required: Schema.optional(Schema.Boolean),
            disabled: Schema.optional(Schema.Boolean),
            value: Schema.String,
            errors: Schema.String.pipe(Schema.Array, Schema.optional),
        }),
        model: Schema.Null,
        message: FieldEvents,
        events: FieldEvents,
    }).make({
        init: () => null,
        update: ($, message) => $.emit(message),
        view: (h) => {
            const { label, description, placeholder, name, path, type = 'text', required, disabled, value, errors = [] } = h.props;
            return KitField(h, {
                props: { disabled, invalid: Array.isReadonlyArrayNonEmpty(errors) || undefined, described: description !== undefined, filled: String.isNonEmpty(value) },
                view: (field) => {
                    const attributes = { 'data-field-control': '', 'data-field-path': path === undefined ? undefined : Formatter.formatJson(path), name, placeholder, required: required === true ? '' : undefined };
                    return field.root(h.div.attr('data-field', '')).children(
                        field.label(h.label.attr('data-field-label', '')).children(label),
                        description === undefined ? undefined : field.description(h.p.attr('data-field-description', '')).children(description),
                        field.error(h.div.attr('data-field-error', ''))?.children(errors.map((error) => h.p.key(error).children(error))),
                        type === 'textarea'
                            ? field
                                  .control(h.textarea)
                                  .attrs(attributes)
                                  .value(value)
                                  .on('input', ({ value: edited }) => FieldEvents.Edited({ value: edited }))
                                  .on('blur', FieldEvents.Left())
                            : Input(h, { element: field.control(h.input).attrs({ ...attributes, type }), props: { value, disabled: field.disabled }, onUpdate: ({ value: edited }) => FieldEvents.Edited({ value: edited }) }).on('blur', FieldEvents.Left()),
                    );
                },
            });
        },
    }),
    {
        Path,
        Focus: Command.make('Field.focus', { args: { ref: Renderer.Ref, path: Path } }, ({ ref, path }) =>
            Renderer.Refs.use((refs) => refs.lookup(ref)).pipe(
                Effect.map(
                    flow(
                        Option.filter((node): node is Element => Predicate.hasProperty(node, 'querySelectorAll')),
                        Option.flatMap((scope) => Array.findFirst(scope.querySelectorAll<HTMLElement>('[data-field-path]'), (control) => Option.exists(Schema.decodeUnknownOption(Located)(control.dataset['fieldPath']), (at) => Equal.equals(at, path)))),
                    ),
                ),
                Effect.flatMap((target) =>
                    Html.Host.useSync((host) =>
                        Option.map(target, (control) => {
                            host.focus(control, { preventScroll: true });
                            host.scrollIntoView(control.closest('[data-field]') ?? control, { block: 'nearest' });
                        }),
                    ),
                ),
                Effect.as(Component.noop),
            ),
        ),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Field };
