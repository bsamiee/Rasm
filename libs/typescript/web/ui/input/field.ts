import type { RecordFields } from '@rasm/records/fields';
import { Array, Effect, Formatter, Option, Predicate, type Record, Schema } from 'effect';
import { Command, Component, Renderer, UiSchema, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Field, FieldProps } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import type { ListItem } from '#/display/list-item';

// --- [TYPES] ---------------------------------------------------------------------------

interface InputField<Value, Msg, R = never> extends ListItem<Msg, R>, StyleOptions {
    readonly key?: string | undefined;
    readonly path?: readonly PropertyKey[] | undefined;
    readonly labelHidden?: boolean | undefined;
    readonly errors?: readonly string[] | undefined;
    readonly warnings?: readonly string[] | undefined;
    readonly required?: boolean | undefined;
    readonly busy?: boolean | undefined;
    readonly above?: View.Input<Msg, R>;
    readonly below?: View.Input<Msg, R>;
    readonly value: Value | null;
    readonly onUpdate?: ((value: Value) => Msg) | undefined;
    readonly onCommit?: ((value: Value) => Msg) | undefined;
    readonly onClear?: Msg | undefined;
    readonly onLeave?: Msg | undefined;
    readonly of?: RecordFields<Record.ReadonlyRecord<string, unknown>>[string] | undefined;
}

interface Frame<Msg, R> extends Omit<InputField<unknown, Msg, R>, 'value' | 'onUpdate' | 'onCommit' | 'onClear'> {
    readonly named: 'label' | 'legend' | 'control' | ((element: Html.H<Msg>['div']) => ReturnType<Html.H<Msg>['div']['attr']>);
    readonly framed?: boolean | undefined;
    readonly filled: boolean;
}

const ControlEvents = UiSchema.TaggedEnum({ Left: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodePath = (path: readonly PropertyKey[]) => Formatter.formatJson(path.map(String));

const left = (payload: unknown) => (Predicate.hasProperty(payload, 'within') && payload.within === true ? undefined : ControlEvents.Left());

const Control = decorate(
    Html.component({ name: 'InputField', props: Schema.Struct({ ...FieldProps.fields, required: Schema.Boolean, busy: Schema.Boolean, labelled: Schema.Boolean }), model: Schema.Null, message: ControlEvents, events: ControlEvents }).make({
        init: () => null,
        update: ($, message) => $.emit(message),
        parts: (p) => {
            const { required, busy, labelled, ...props } = p.props;
            const labelId = p.id('label');
            const states = { required: required ? '' : undefined, 'aria-busy': busy ? ('true' as const) : undefined };
            return p.child(Field, {
                props,
                parts: (field) => ({
                    ...field,
                    control: p.part(field.control, (b) =>
                        b
                            .attrs({ ...states, 'aria-labelledby': labelled ? labelId : undefined })
                            .on('blur', ControlEvents.Left())
                            .forward((node) => (node.tag === 'input' || node.tag === 'textarea' ? node.attr('readonly', busy ? '' : node.elementAttrs['readonly']) : node)),
                    ),
                    label: p.part(field.label, (b) => b.attr('id', labelId)),
                    unit: p.part(field.label, (b) => b.attr('aria-hidden', 'true').on('mousedown', () => undefined, { preventDefault: 'always' })),
                    member: p.part(field.member, (b) => b.attrs(states)),
                    group: p.part(field.group, (b) => b.on('focusout', left)),
                    focusWithin: p.part(field.focusWithin, (b) => b.on('focusout', left)),
                }),
            });
        },
    }),
    'Field',
);

const draw = <Msg, R = never>(
    h: Html.H<Msg>,
    { key, path, label, labelHidden = false, description, errors = [], warnings = [], required = false, busy = false, disabled = false, leading, trailing, above, below, size, tone, variant, density, scheme, named, framed = false, filled, onLeave }: Frame<Msg, R>,
    control: (field: Component.Headless.Parts<typeof Control>) => View.Content<Msg, R>,
) => {
    const notes = [description, disabled].filter(Predicate.isString);
    const described = notes.length + warnings.length > 0;
    return Control(h, {
        ...(key !== undefined && { key }),
        props: { disabled: disabled !== false, invalid: Array.isReadonlyArrayNonEmpty(errors) || undefined, described, filled, required, busy, labelled: named === 'label' },
        onEmit: { Left: () => onLeave },
        view: (field) => {
            const slot = (part: 'above' | 'leading' | 'trailing' | 'below', content: View.Input<Msg, R>) =>
                named === 'label' && Predicate.isString(content) ? field.unit(h.label.key(part)).attr('part', `${part} unit`).children(content) : Array.match(View.children([content]), { onEmpty: () => undefined, onNonEmpty: (nodes) => View.withContent(h.span.key(part).attr('part', part), nodes) });
            const units = named === 'label' ? [leading, trailing].filter(Predicate.isString) : [];
            const name = Predicate.isFunction(named) ? named(h.div) : { label: () => field.label(h.label), legend: () => field.legend(h.span), control: () => undefined }[named]();
            const drawn = [slot('above', above), slot('leading', leading), control(field), slot('trailing', trailing), slot('below', below)];
            return field.root(h.div.attr('data-path', path === undefined ? undefined : encodePath(path))).children(
                name?.attrs({ 'data-visually-hidden': labelHidden ? '' : undefined }).children(label, units.length === 0 ? undefined : h.span.attr('data-visually-hidden', '').children(` ${units.join(' ')}`), required ? h.span.attrs({ part: 'required', 'aria-hidden': 'true' }).children('*') : undefined),
                described
                    ? field
                          .description(h.div)
                          .attr('data-disabled', undefined)
                          .children(
                              notes.map((note, index) => h.p.key(`note-${index}`).children(note)),
                              Array.dedupe(warnings).map((warning) => h.p.key(warning).attr('data-tone', 'warning').children(warning)),
                          )
                    : undefined,
                framed
                    ? decorate(h.div.key('frame'), 'inputGroup', { size, tone, variant, density, scheme })
                          .attr('aria-busy', busy ? 'true' : undefined)
                          .children(drawn)
                    : drawn,
                field.error(h.div)?.children(Array.dedupe(errors).map((error) => h.p.key(error).children(error))),
            );
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const InputField = Object.assign(draw, {
    Focus: Command.make('InputField.focus', { args: { within: Renderer.Ref, path: Schema.Array(Schema.PropertyKey) } }, ({ within, path }) =>
        Renderer.Refs.use((refs) => refs.lookup(within)).pipe(
            Effect.map((scope) =>
                scope.pipe(
                    Option.filter((node): node is Element => Predicate.hasProperty(node, 'querySelector')),
                    Option.flatMap((node) => Array.findFirst([`[data-path="${CSS.escape(encodePath(path))}"]`, `[data-path^="${CSS.escape(`${encodePath(path).slice(0, -1)},`)}"]`], (selector) => Option.fromNullOr(node.querySelector(selector)))),
                    Option.flatMap((field) => Array.findFirst(['[aria-invalid="true"]:not([type="hidden"])', ':checked', '[part~="Field-control"]', '[part~="Field-member"]', 'button:not(:disabled)'], (selector) => Option.fromNullOr(field.querySelector<HTMLElement>(selector)))),
                ),
            ),
            Effect.flatMap(
                Option.match({
                    onNone: () => Effect.void,
                    onSome: (control) =>
                        Html.Host.useSync((host) => {
                            host.focus(control, { preventScroll: true });
                            host.scrollIntoView(control.closest('[data-path]') ?? control, { block: 'nearest' });
                        }),
                }),
            ),
            Effect.as(Component.noop),
        ),
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputField };
