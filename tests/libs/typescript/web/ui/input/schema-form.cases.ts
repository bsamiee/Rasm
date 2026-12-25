import { InputErrorSummary } from '@rasm/web-ui/input/error-summary';
import { InputField } from '@rasm/web-ui/input/field';
import { SchemaForm } from '@rasm/web-ui/input/schema-form';
import { Array, Effect, Schema } from 'effect';
import { AsyncResult, Atom, AtomRegistry } from 'effect/reactivity';
import { Command, Component, UiAtom, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Input } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Line = Schema.Struct({ code: Schema.String.check(Schema.isNonEmpty({ message: 'Enter a code' })), note: Schema.optionalKey(Schema.String) });

const Order = Schema.Struct({
    customer: Schema.String.check(Schema.isNonEmpty({ message: 'Enter a name' })),
    address: Schema.Struct({ city: Schema.String, street: Schema.String }),
    lines: Schema.Array(Line).check(Schema.isMinLength(1), Schema.isMaxLength(3)),
    payment: Schema.optionalKey(Schema.TaggedUnion({ Card: { number: Schema.String }, Cash: {} })),
});

const Refusal = Schema.Struct({ path: Schema.Array(Schema.Union([Schema.String, Schema.Finite])), message: Schema.String });

// --- [FIXTURES] ------------------------------------------------------------------------

const Sent = UiAtom.share(Atom.make<readonly string[]>([]).pipe(Atom.keepAlive), { name: 'Sent' });

const Answer = UiAtom.share(Atom.make<AsyncResult.AsyncResult<void, typeof Refusal.Type>>(AsyncResult.initial()).pipe(Atom.keepAlive), { name: 'Answer' });

class SaveOrder extends Command.Service<SaveOrder>()('@rasm/test-web-ui/input/schema-form.cases/SaveOrder', { args: { value: Schema.toType(Order), changed: Schema.Array(Schema.String) }, success: Schema.toType(Order), error: Refusal }) {
    static readonly layer = this.toLayer(
        Effect.map(AtomRegistry.AtomRegistry, (registry) => ({ value, changed }) => {
            registry.update(Sent.atom, Array.append(changed.join(' ')));
            registry.set(Answer.atom, AsyncResult.initial(true));
            return Effect.as(AtomRegistry.getResult(registry, Answer.atom, { suspendOnWaiting: true }), value);
        }),
    );
}

const drawText = <Msg>(h: Html.H<Msg>, field: InputField<string, Msg>): View.Child<Msg> =>
    InputField(h, { ...field, labelElement: 'label', hasFrame: true, filled: (field.value ?? '') !== '' }, (control) => Input(h, { element: control.control(h.input), props: { value: field.value ?? '' }, onUpdate: ({ value }) => field.onUpdate?.(value) }));

const drawAction = <Msg>(h: Html.H<Msg>, action: { readonly id: string; readonly label: string; readonly message: Msg } | undefined, label?: string) => (action === undefined ? undefined : Button(h, { element: h.button.key(action.id).attr('type', 'button'), onPress: action.message }).children(label ?? action.label));

const OrderForm = SchemaForm.of(Order, (h, form) => [
    drawText(h, form.fields.customer),
    drawText(h, form.fields.address.fields.city),
    drawText(h, form.fields.address.fields.street),
    form.fields.lines.rows.map(({ key, field, remove, earlier }) =>
        h.fieldset
            .key(key)
            .attr('aria-label', field.label)
            .children(drawText(h, { ...field.fields.code, label: `Code ${field.label}` }), drawAction(h, remove, `Remove ${field.label}`), drawAction(h, earlier, `Raise ${field.label}`)),
    ),
    drawAction(h, form.fields.lines.add),
    Button(h, { onPress: form.fields.payment.tag.onCommit('Card') }).children('Card'),
    Button(h, { onPress: form.fields.payment.tag.onCommit('Cash') }).children('Cash'),
    form.fields.payment.cases.Card === undefined ? undefined : drawText(h, form.fields.payment.cases.Card.fields.number),
    drawAction(h, form.submit),
    drawAction(h, form.reset),
    h.output.attr('aria-label', 'Status').children(form.status),
    InputErrorSummary(h, { props: { issues: form.issues, autofocus: false }, onEmit: { Selected: ({ path }) => form.focus(path) } }),
]);

const Message = UiSchema.TaggedEnum({ Loaded: { value: Schema.toType(Order) }, Drafted: { draft: OrderForm.Draft }, Undone: {}, Answered: { answer: AsyncResult.Schema({ success: Schema.Void, error: Refusal }) } });

const Page = Html.component({
    name: 'Page',
    props: Schema.Struct({ commit: Schema.Literals(['submit', 'field']), title: Schema.optional(Schema.String), refusal: Schema.optional(Refusal) }),
    model: Schema.Struct({ value: Schema.toType(Order), drafts: Schema.Array(OrderForm.Draft) }),
    message: Message,
    reads: { sent: Sent },
}).make({
    init: () => ({ value: { customer: 'Ada', address: { city: 'Paris', street: 'Rue 1' }, lines: [{ code: 'A' }, { code: 'B' }] }, drafts: [] }),
    update: { Loaded: ($, { value }) => $.evolve({ value }), Drafted: ($, { draft }) => $.evolve({ drafts: [...$.model.drafts, draft] }), Undone: ($) => $.evolve({ drafts: $.model.drafts.slice(0, 1) }), Answered: ($, { answer }) => $.run(Answer.set(answer)) },
    view: (h, { value, drafts }) =>
        h.main(
            OrderForm(h, { value, draft: drafts.at(-1), onDraft: (draft) => Message.Drafted({ draft }), title: h.props.title, commit: h.props.commit, save: (change) => SaveOrder.make({ value: change.value, changed: Object.keys(change.changed) }), toIssues: (error) => [error] }),
            Button(h, { onPress: Message.Loaded({ value: { ...value, customer: 'Ada Lovelace' } }) }).children('Load'),
            Button(h, { onPress: Message.Undone() }).children('Undo'),
            Button(h, { onPress: Message.Answered({ answer: h.props.refusal === undefined ? AsyncResult.success(undefined) : AsyncResult.fail(h.props.refusal) }) }).children('Answer'),
            h.output.attr('aria-label', 'Sent').children(h.reads.sent.join(', ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SchemaFormCases = Case.make(Component.provide(Page, SaveOrder.layer), { whole: { props: { commit: 'submit' }, layer: AtomRegistry.layer }, each: { props: { commit: 'field' }, layer: AtomRegistry.layer } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SchemaFormCases };
