import { Array, Effect, Formatter, flow, Option, Predicate, Schema, String, Struct } from 'effect';
import { Command, Component, Renderer, UiSchema, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Input, Field as KitField } from 'effect/ui/kit';

// --- [MODELS] --------------------------------------------------------------------------

const Path = Schema.Array(Schema.PropertyKey);

const FieldEvents = UiSchema.TaggedEnum({ Edited: { value: Schema.String }, Left: {} });

const InputRef: Schema.Codec<Renderer.Ref<HTMLInputElement>, string> = Renderer.Ref;

const TextAreaRef: Schema.Codec<Renderer.Ref<HTMLTextAreaElement>, string> = Renderer.Ref;

const ControlRef = Schema.Union([InputRef, TextAreaRef]);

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const narrowRef = <Node>(ref: Renderer.Ref<HTMLInputElement> | Renderer.Ref<HTMLTextAreaElement>): Renderer.Ref<Node> => ({
    name: ref.name,
    key: ref.key,
    at: (row) => narrowRef<Node>(ref.at(row)),
});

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
        props: Schema.Struct({
            ...SharedProps,
            placeholder: Schema.optional(Schema.String),
            name: Schema.optional(Schema.String),
            type: Schema.optional(Schema.Literals(['text', 'email', 'url', 'tel', 'search', 'password', 'textarea'])),
            autofocus: Schema.optional(Schema.Boolean),
            ref: Schema.optional(ControlRef),
            value: Schema.String,
        }),
        model: Schema.Null,
        message: FieldEvents,
        events: FieldEvents,
    }).make({
        init: () => null,
        update: ($, message) => $.emit(message),
        view: (h) => {
            const { placeholder, name, type = 'text', autofocus, ref, value } = h.props;
            return Parts(h, {
                props: { ...Struct.pick(h.props, Struct.keys(SharedProps)), filled: String.isNonEmpty(value) },
                view: (field) => {
                    const attributes = { name, placeholder, autofocus: autofocus === true ? '' : undefined };
                    const inputEl = field.control(h.input).attrs({ ...attributes, type });
                    const textareaEl = field.control(h.textarea).attrs(attributes);
                    return field.root(h.div).children(
                        field.label(h.label),
                        field.description?.(h.p),
                        field.error(h.div)?.children(field.errors.map((e) => h.p.key(e).children(e))),
                        type === 'textarea'
                            ? (ref === undefined ? textareaEl : textareaEl.ref(narrowRef<HTMLTextAreaElement>(ref)))
                                  .value(value)
                                  .on('input', ({ value: edited }) => FieldEvents.Edited({ value: edited }))
                                  .on('blur', FieldEvents.Left())
                            : Input(h, { element: ref === undefined ? inputEl : inputEl.ref(narrowRef<HTMLInputElement>(ref)), props: { value, disabled: field.disabled }, onUpdate: ({ value: edited }) => FieldEvents.Edited({ value: edited }) }).on('blur', FieldEvents.Left()),
                    );
                },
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
