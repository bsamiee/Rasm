import { Array, Effect, Formatter, flow, Option, Predicate, Schema, String, Struct } from 'effect';
import { Command, Component, Renderer, UiSchema, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Input, Field as KitField } from 'effect/ui/kit';

// --- [MODELS] --------------------------------------------------------------------------

const Path = Schema.Array(Schema.PropertyKey);

const FieldEvents = UiSchema.TaggedEnum({ Edited: { value: Schema.String }, Left: {} });

const refSchema = <Node>(): Schema.Codec<Renderer.Ref<Node>, string> => Renderer.Ref;

const InputType = Schema.Literals(['text', 'email', 'url', 'tel', 'search', 'password']);

const SharedProps = {
    id: Schema.optional(Schema.String),
    label: Schema.String,
    description: Schema.optional(Schema.String),
    path: Schema.optional(Path),
    required: Schema.optional(Schema.Boolean),
    disabled: Schema.optional(Schema.Boolean),
    filled: Schema.optional(Schema.Boolean),
    errors: Schema.String.pipe(Schema.Array, Schema.optional),
};

const ControlProps = {
    ...SharedProps,
    placeholder: Schema.optional(Schema.String),
    name: Schema.optional(Schema.String),
    autofocus: Schema.optional(Schema.Boolean),
    value: Schema.String,
};

const FieldProps = Schema.Union([
    Schema.Struct({ ...ControlProps, type: Schema.Literal('textarea'), ref: Schema.optional(refSchema<HTMLTextAreaElement>()) }),
    Schema.Struct({ ...ControlProps, type: Schema.optional(InputType), ref: Schema.optional(refSchema<HTMLInputElement>()) }),
    Schema.Struct({ ...ControlProps, type: Schema.optional(Schema.Union([InputType, Schema.Literal('textarea')])), ref: Schema.optional(Schema.Undefined) }),
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Parts = Html.component({ name: 'FormFieldParts', props: Schema.Struct(SharedProps), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    parts: (p) => {
        const { id, label, description, path, required, disabled, filled, errors = [] } = p.props;
        const encodedPath = path === undefined ? undefined : Formatter.formatJson(path);
        return p.child(KitField, {
            props: { id, disabled, invalid: Array.isReadonlyArrayNonEmpty(errors) || undefined, described: description !== undefined, filled },
            parts: (field) => {
                const root = p.part(field.root, (b) => b.attr('data-field', ''));
                const errorBox = p.part((b) => b.attr('data-field-error', ''));
                return {
                    disabled: field.disabled,
                    invalid: field.invalid,
                    errors,
                    encodedPath,
                    root,
                    group: View.wrapPart(root, <B extends View.PartTarget<string>>(element: B) => root(field.group(element))),
                    label: p.part(field.label, (b) => b.attr('data-field-label', '').children(label)),
                    legend: p.part(field.legend, (b) => b.attr('data-field-label', '').children(label)),
                    description: description === undefined ? undefined : p.part(field.description, (b) => b.attr('data-field-description', '').children(description)),
                    error: <B extends View.PartTarget<string>>(element: B) => field.error(errorBox(element)),
                    control: p.part(field.control, (b) => b.attrs({ 'data-field-control': '', 'data-field-path': encodedPath, required: required === true ? '' : undefined })),
                    member: p.part(field.member, (b) => b.attrs({ required: required === true ? '' : undefined })),
                };
            },
        });
    },
});

const Field = Object.assign(
    Html.component({
        name: 'FormField',
        props: FieldProps,
        model: Schema.Null,
        message: FieldEvents,
        events: FieldEvents,
    }).make({
        init: () => null,
        update: ($, message) => $.emit(message),
        view: (h) => {
            const { props } = h;
            const attributes = { name: props.name, placeholder: props.placeholder, autofocus: props.autofocus === true ? '' : undefined };
            return Parts(h, {
                props: { ...Struct.pick(props, Struct.keys(SharedProps)), filled: String.isNonEmpty(props.value) },
                view: (field) =>
                    field.root(h.div).children(
                        field.label(h.label),
                        field.description?.(h.p),
                        field.error(h.div)?.children(field.errors.map((e) => h.p.key(e).children(e))),
                        props.type === 'textarea'
                            ? (props.ref === undefined ? field.control(h.textarea).attrs(attributes) : field.control(h.textarea).attrs(attributes).ref(props.ref))
                                  .value(props.value)
                                  .on('input', ({ value }) => FieldEvents.Edited({ value }))
                                  .on('blur', FieldEvents.Left())
                            : Input(h, {
                                  element:
                                      props.ref === undefined
                                          ? field.control(h.input).attrs({ ...attributes, type: props.type ?? 'text' })
                                          : field
                                                .control(h.input)
                                                .attrs({ ...attributes, type: props.type ?? 'text' })
                                                .ref(props.ref),
                                  props: { value: props.value, disabled: field.disabled },
                                  onUpdate: ({ value }) => FieldEvents.Edited({ value }),
                              }).on('blur', FieldEvents.Left()),
                    ),
            });
        },
    }),
    {
        Path,
        Parts,
        Focus: Command.make('Field.focus', { args: { ref: Renderer.Ref, path: Path } }, ({ ref, path }) =>
            Renderer.Refs.use((refs) => refs.lookup(ref)).pipe(
                Effect.map(
                    flow(
                        Option.filter((node): node is Element => Predicate.hasProperty(node, 'querySelector')),
                        Option.flatMap((scope) => Option.fromNullOr(scope.querySelector<HTMLElement>(`[data-field-path="${CSS.escape(Formatter.formatJson(path))}"]`))),
                    ),
                ),
                Effect.flatMap(
                    flow(
                        Option.map((control) =>
                            Html.Host.useSync((host) => {
                                host.focus(control, { preventScroll: true });
                                host.scrollIntoView(control.closest('[data-field]') ?? control, { block: 'nearest' });
                            }),
                        ),
                        Effect.transposeOption,
                    ),
                ),
                Effect.as(Component.noop),
            ),
        ),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Field };
