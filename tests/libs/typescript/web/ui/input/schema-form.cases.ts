import { InputErrorSummary } from '@rasm/web-ui/input/error-summary';
import { InputField } from '@rasm/web-ui/input/field';
import { SchemaForm } from '@rasm/web-ui/input/schema-form';
import { Deferred, Effect, Layer, MutableRef, Option, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Command, UiSchema, type View } from 'effect/ui';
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

type Order = typeof Order.Type;

class RefusedError extends Schema.TaggedError<RefusedError, { readonly brand: unique symbol }>()('RefusedError', { path: Schema.Array(Schema.Union([Schema.String, Schema.Finite])), message: Schema.String }) {}

// --- [FIXTURES] ------------------------------------------------------------------------

const stored: Order = { customer: 'Ada', address: { city: 'Paris', street: 'Rue 1' }, lines: [{ code: 'A' }, { code: 'B' }] };

const Server = { sent: MutableRef.make<readonly { readonly value: Order; readonly changed: readonly string[] }[]>([]), answer: MutableRef.make(Option.none<Deferred.Deferred<Order, RefusedError>>()), stored };

class SaveOrder extends Command.Service<SaveOrder>()('@rasm/test-web-ui/input/schema-form.cases/SaveOrder', { args: { value: Schema.toType(Order), changed: Schema.Array(Schema.String) }, success: Schema.toType(Order), error: RefusedError }) {
    static readonly layer = SaveOrder.toLayer(({ value, changed }) =>
        Effect.suspend(() => {
            const answer = Deferred.makeUnsafe<Order, RefusedError>();
            MutableRef.update(Server.sent, (requests) => [...requests, { value, changed }]);
            MutableRef.set(Server.answer, Option.some(answer));
            return Deferred.await(answer);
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

const Message = UiSchema.TaggedEnum({ Loaded: { value: Schema.toType(Order) }, Drafted: { draft: OrderForm.Draft }, Undone: {} });

const Page = Html.component({ name: 'Page', props: Schema.Struct({ commit: Schema.Literals(['submit', 'field']), title: Schema.optional(Schema.String) }), model: Schema.Struct({ value: Schema.toType(Order), drafts: Schema.Array(OrderForm.Draft) }), message: Message }).make({
    init: () => ({ value: Server.stored, drafts: [] }),
    update: { Loaded: ($, { value }) => $.evolve({ value }), Drafted: ($, { draft }) => $.evolve({ drafts: [...$.model.drafts, draft] }), Undone: ($) => $.evolve({ drafts: $.model.drafts.slice(0, 1) }) },
    view: (h, { value, drafts }) =>
        h.main(
            OrderForm(h, { value, draft: drafts.at(-1), onDraft: (draft) => Message.Drafted({ draft }), title: h.props.title, commit: h.props.commit, save: (change) => SaveOrder.make({ value: change.value, changed: Object.keys(change.changed) }), toIssues: (error) => [error] }),
            Button(h, { onPress: Message.Loaded({ value: { ...value, customer: 'Ada Lovelace' } }) }).children('Load'),
            Button(h, { onPress: Message.Undone() }).children('Undo'),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SchemaFormCases = Case.make(Page, { whole: { props: { commit: 'submit' }, layer: Layer.merge(AtomRegistry.layer, SaveOrder.layer) }, each: { props: { commit: 'field' }, layer: Layer.merge(AtomRegistry.layer, SaveOrder.layer) } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Page, RefusedError, SaveOrder, SchemaFormCases, Server };
