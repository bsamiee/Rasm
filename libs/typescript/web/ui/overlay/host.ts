import { Array, Context, Deferred, Effect, flow, Layer, Number, Option, Predicate, Ref, Schema } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, type Component, Mount, UiAtom, UiSchema, Validation, type View } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { AlertDialog, Button, Dialog, Drawer, DrawerSwipeDirection, Popover, PopoverProps, ToastProvider, Toaster, ToasterRelay } from 'effect/ui/kit';
import { Field } from '#/form/field';
import { Messages } from '#/messages';
import { decodePixels } from '#/pixels';

// --- [TYPES] ---------------------------------------------------------------------------

type Requirements = AtomRegistry.AtomRegistry;

type Spec<A, P, E> = {
    readonly kind: (typeof Kind)['Type'];
    readonly result: Schema.Codec<A, unknown>;
    readonly content: Component.Mountable<P, E, Requirements>;
    readonly props: P;
    readonly resolve: (event: E) => Option.Option<A>;
};

type LayerEntry = Pick<Spec<unknown, unknown, unknown>, 'kind'> & {
    readonly id: number;
    readonly open: boolean;
    readonly done: Deferred.Deferred<Option.Option<unknown>>;
    readonly draw: (h: Html.H<(typeof Signal)['Type']>) => View.Child<(typeof Signal)['Type'], Requirements>;
};

// --- [MODELS] --------------------------------------------------------------------------

const Labelled = { title: Schema.String, description: Schema.optionalKey(Schema.String) };

const Kind = Schema.TaggedUnion({
    Dialog: Labelled,
    Alert: Labelled,
    Drawer: { ...Labelled, edge: DrawerSwipeDirection },
    Popover: { anchor: PopoverProps.fields.anchor.schema, side: PopoverProps.fields.side.schema, align: PopoverProps.fields.align.schema },
});

const outcomes = { Answered: { id: Schema.Int, value: Schema.Unknown }, Dismissed: { id: Schema.Int }, Closed: { id: Schema.Int } };

const Outcome = UiSchema.TaggedEnum(outcomes);

const Signal = UiSchema.TaggedEnum({ ...outcomes, Measured: { sideOffset: Schema.Option(Schema.Finite) } });

const Alert = { body: Schema.optionalKey(Schema.String), accept: Schema.String, reject: Schema.String, destructive: Schema.optionalKey(Schema.Boolean) };

const PromptFields = { label: Schema.String, submit: Schema.String, reject: Schema.String, placeholder: Schema.optionalKey(Schema.String), initial: Schema.optionalKey(Schema.String) };

const Check = {
    required: Schema.optionalKey(Schema.String),
    rules: Schema.declare((rule): rule is Validation.Rule<string> => Array.isArray(rule) && Predicate.isTupleOf(rule, 2) && Predicate.isFunction(rule[0])).pipe(Schema.Array, Schema.optionalKey),
};

const Listing = { items: Schema.NonEmptyArray(Schema.Struct({ label: Schema.String, description: Schema.optionalKey(Schema.String), disabled: Schema.optionalKey(Schema.Boolean) })) };

const Confirmation = Schema.Struct({ title: Schema.String, ...Alert });

const Question = Schema.Struct({ title: Schema.String, ...PromptFields, ...Check });

const Choice = Schema.Struct({ title: Schema.String, ...Listing });

const PromptValidation = Validation.make({ value: {} });

const SideOffset = Mount.make('SideOffset', {}, (node: Element) => Effect.sync(() => decodePixels(getComputedStyle(node).getPropertyValue('--space-3xs'))));

// --- [SERVICES] ------------------------------------------------------------------------

class Complete extends Command.Service<Complete>()('@rasm/web-ui/overlay/host/Complete', { args: { outcome: Outcome } }) {}

class Confirm extends Command.Service<Confirm>()('@rasm/web-ui/overlay/host/Confirm', { args: Confirmation, success: Schema.Boolean }) {
    static override readonly args = Confirmation;

    static readonly #Message = UiSchema.TaggedEnum({ Answered: { value: Confirm.success } });

    static readonly #content = Html.component({
        name: 'Confirm',
        props: Schema.Struct(Alert),
        model: Schema.Null,
        message: Confirm.#Message,
        events: Confirm.#Message,
    }).make({
        init: () => null,
        update: ($, answer) => $.emit(answer),
        view: (h) => {
            const { accept, reject, destructive = false } = h.props;
            return h.div
                .attr('data-overlay-actions', '')
                .children(
                    Button(h, { element: h.button.attr('data-overlay-reject', '').attr('autofocus', destructive ? '' : undefined), onPress: Confirm.#Message.Answered({ value: false }) }).children(reject),
                    Button(h, { element: h.button.attr('data-overlay-accept', '').attr('autofocus', destructive ? undefined : ''), onPress: Confirm.#Message.Answered({ value: true }) }).children(accept),
                );
        },
    });

    static readonly open = ({ title, ...alert }: Command.ArgsOf<typeof Confirmation>) =>
        Overlay.use((overlay) => overlay.open({ kind: Kind.cases.Alert.make({ title, ...(alert.body === undefined ? {} : { description: alert.body }) }), result: Confirm.success, content: Confirm.#content, props: alert, resolve: answered })).pipe(Effect.map(Option.getOrElse(() => false)));
}

class Prompt extends Command.Service<Prompt>()('@rasm/web-ui/overlay/host/Prompt', { args: Question, success: Schema.Option(Schema.String) }) {
    static override readonly args = Question;

    static readonly #Message = UiSchema.TaggedEnum({ Edited: { value: Schema.String }, Submitted: {}, Answered: { value: Prompt.success } });

    static readonly #content = Html.component({
        name: 'Prompt',
        props: Schema.Struct({ ...PromptFields, validation: Schema.declare((held): held is typeof PromptValidation => Predicate.hasProperty(held, 'validate')) }),
        model: PromptValidation.State,
        message: Prompt.#Message,
        events: Prompt.#Message.cases.Answered,
    }).make({
        init: ($) => $.props.validation.init({ value: $.props.initial ?? '' }),
        update: ($, message) => {
            const { validation } = $.props;
            return Prompt.#Message.match(message, {
                Edited: ({ value }) => validation.change($.model, 'value', value),
                Submitted: () => {
                    const tried = validation.submit($.model);
                    return Option.match(validation.validate(tried).value, { onNone: () => tried, onSome: ({ value }) => $.emit(Prompt.#Message.Answered({ value: Option.some(value) })) });
                },
                Answered: (answer) => $.emit(answer),
            });
        },
        view: (h, form) => {
            const { label, submit, reject, placeholder, validation } = h.props;
            const field = validation.validate(form).fields.value;
            return h.form
                .on('submit', () => Prompt.#Message.Submitted(), { preventDefault: true })
                .children(
                    Field(h, {
                        key: 'value',
                        props: { label, placeholder, autofocus: true, value: field.value, errors: Predicate.isTagged(field, 'Invalid') ? field.errors : [] },
                        onEmit: { Edited: ({ value }) => Prompt.#Message.Edited({ value }), Left: () => undefined },
                    }),
                    h.div.attr('data-overlay-actions', '').children(Button(h, { element: h.button.attr('type', 'button').attr('data-overlay-reject', ''), onPress: Prompt.#Message.Answered({ value: Option.none() }) }).children(reject), h.button.attr('type', 'submit').attr('data-overlay-accept', '').children(submit)),
                );
        },
    });

    static readonly open = ({ title, required, rules, ...field }: Command.ArgsOf<typeof Question>) =>
        Overlay.use((overlay) => overlay.open({ kind: Kind.cases.Dialog.make({ title }), result: Prompt.success, content: Prompt.#content, props: { ...field, validation: Validation.make({ value: { required, rules } }) }, resolve: answered })).pipe(Effect.map(Option.flatten));
}

class Choose extends Command.Service<Choose>()('@rasm/web-ui/overlay/host/Choose', { args: Choice, success: Schema.Option(Schema.Int) }) {
    static override readonly args = Choice;

    static readonly #Message = UiSchema.TaggedEnum({ Answered: { value: Schema.Int } });

    static readonly #content = Html.component({
        name: 'Choose',
        props: Schema.Struct(Listing),
        model: Schema.Null,
        message: Choose.#Message,
        events: Choose.#Message,
    }).make({
        init: () => null,
        update: ($, answer) => $.emit(answer),
        view: (h) =>
            h.ul
                .attr('data-overlay-choices', '')
                .children(
                    h.props.items.map(({ label, description, disabled = false }, index) =>
                        h.li
                            .key(String(index))
                            .children(
                                Button(h, { element: h.button.attr('autofocus', index === 0 ? '' : undefined), props: { disabled }, onPress: Choose.#Message.Answered({ value: index }) }).children(label, description === undefined ? undefined : h.span.attr('data-overlay-choice-description', '').children(description)),
                            ),
                    ),
                ),
    });

    static readonly open = ({ title, ...listing }: Command.ArgsOf<typeof Choice>) => Overlay.use((overlay) => overlay.open({ kind: Kind.cases.Dialog.make({ title }), result: Schema.Int, content: Choose.#content, props: listing, resolve: answered }));
}

class Overlay extends Context.Service<
    Overlay,
    {
        readonly open: <A, P, E>(spec: Spec<A, P, E>) => Effect.Effect<Option.Option<A>>;
        readonly resolve: (outcome: (typeof Outcome)['Type']) => Effect.Effect<void>;
    }
>()('@rasm/web-ui/overlay/host/Overlay') {
    // --- [SCHEMAS]

    static readonly Kind = Kind;

    static readonly Outcome = Outcome;

    static readonly Complete = Complete;

    static readonly Confirm = Confirm;

    static readonly Prompt = Prompt;

    static readonly Choose = Choose;

    // --- [STATE]

    static readonly stack = Atom.make<readonly LayerEntry[]>([]).pipe(Atom.keepAlive);

    static readonly atom = UiAtom.share(Overlay.stack, { name: 'Overlay' });

    // --- [COMPOSITION]

    static readonly Host = Html.component({
        name: 'Overlay',
        model: Schema.Option(Schema.Finite),
        message: Signal,
        reads: { layers: Overlay.atom, locale: { provider: Messages.Locale, optional: true } },
    }).make({
        init: () => Option.none(),
        update: ($, signal) => Signal.matchOrElse(signal, { Measured: ({ sideOffset }) => sideOffset }, (outcome) => $.run(Complete.make({ outcome }))),
        view: (h, sideOffset) => {
            const { close } = Messages.builtin(h.reads.locale);
            return ToastProvider(h, {
                view: (toasts) =>
                    h.div
                        .attr('data-overlay', '')
                        .onMount(SideOffset().pipe(Mount.map((measured) => Signal.Measured({ sideOffset: measured }))))
                        .children(
                            ToasterRelay(h, {}),
                            toasts
                                .viewport(h.div.attr('data-overlay-toasts', ''))
                                .children(
                                    toasts.toasts.map((toast) =>
                                        toasts
                                            .root({ element: h.div.key(toast.id).attrs({ 'data-overlay-toast': '', 'data-surface': 'elevated' }), toast })
                                            .children(
                                                toasts
                                                    .content({ element: h.div.attr('data-overlay-toast-content', ''), toast })
                                                    .children(toasts.title({ element: h.p.attr('data-overlay-toast-title', ''), toast }).children(toast.title), toasts.description({ element: h.p.attr('data-overlay-toast-description', ''), toast }).children(toast.description)),
                                                toasts.close({ element: h.button.attr('data-overlay-close', ''), toast }).children(close),
                                            ),
                                    ),
                                ),
                            h.reads.layers.map((entry) => Overlay.#surface(h, entry, Option.getOrUndefined(sideOffset))),
                        ),
            });
        },
    });

    static readonly #surface = (h: Html.H<(typeof Signal)['Type']>, { id, open, kind, draw }: LayerEntry, sideOffset: number | undefined) => {
        const key = String(id);
        const close = { RequestedClose: () => Outcome.Dismissed({ id }), RequestedOpen: () => undefined, Settled: ({ open: shown }: { readonly open: boolean }) => (shown ? undefined : Outcome.Closed({ id })) };
        const framed = (parts: { readonly title: Component.Headless.Parts<typeof Dialog>['title']; readonly description: Component.Headless.Parts<typeof Dialog>['description'] }, { title, description }: { readonly title: string; readonly description?: string | undefined }) => [
            parts.title(h.h2.attr('data-overlay-title', '')).children(title),
            description === undefined ? undefined : parts.description(h.p.attr('data-overlay-description', '')).children(description),
            draw(h),
        ];
        const centered = (modal: typeof AlertDialog, labels: { readonly title: string; readonly description?: string | undefined }) =>
            modal(h, {
                key,
                props: { open },
                onEmit: close,
                view: (dialog) =>
                    h.div.children(dialog.portal(h.div)?.children(dialog.backdrop(h.div.attr('data-overlay-backdrop', '')), dialog.viewport(h.div.attr('data-overlay-viewport', '')).children(dialog.popup(h.div.attrs({ 'data-overlay-popup': '', 'data-surface': 'elevated' })).children(framed(dialog, labels))))),
            });
        return Kind.match(kind, {
            Dialog: (labels) => centered(Dialog, labels),
            Alert: (labels) => centered(AlertDialog, labels),
            Drawer: ({ edge, ...labels }) =>
                Drawer(h, {
                    key,
                    props: { open, swipeDirection: edge },
                    onEmit: { ...close, Snapped: () => undefined },
                    view: (drawer) =>
                        h.div.children(
                            drawer
                                .portal(h.div)
                                ?.children(drawer.backdrop(h.div.attr('data-overlay-backdrop', '')), drawer.viewport(h.div.attr('data-overlay-viewport', '')).children(drawer.popup(h.div.attrs({ 'data-overlay-popup': '', 'data-surface': 'elevated' })).children(drawer.content(h.div).children(framed(drawer, labels))))),
                        ),
                }),
            Popover: ({ anchor, side, align }) =>
                Popover(h, {
                    key,
                    props: { open, anchor, side, align, sideOffset },
                    onEmit: close,
                    view: (popover) => h.div.children(popover.portal(h.div)?.children(popover.positioner(h.div).children(popover.popup(h.div.attrs({ 'data-overlay-popup': '', 'data-surface': 'elevated' })).children(draw(h))))),
                }),
        });
    };

    // --- [LAYERS]

    static readonly #implement = <A, B>(open: (args: A) => Effect.Effect<B, never, Overlay>) => Effect.map(Effect.context<Overlay>(), (context) => flow(open, Effect.provideContext(context)));

    static readonly layer = Layer.mergeAll(
        Complete.toLayer(Overlay.#implement(({ outcome }: { readonly outcome: (typeof Outcome)['Type'] }) => Overlay.use((overlay) => overlay.resolve(outcome)))),
        Confirm.toLayer(Overlay.#implement(Confirm.open)),
        Prompt.toLayer(Overlay.#implement(Prompt.open)),
        Choose.toLayer(Overlay.#implement(Choose.open)),
    ).pipe(
        Layer.provideMerge(
            Layer.effect(
                Overlay,
                Effect.gen(function* () {
                    const registry = yield* AtomRegistry.AtomRegistry;
                    const counter = yield* Ref.make(0);
                    const complete = (id: number, outcome: Option.Option<unknown>) =>
                        Array.findFirst(registry.get(Overlay.stack), (held) => held.id === id).pipe(
                            Option.map(({ done }) => Deferred.succeed(done, outcome)),
                            Effect.transposeOption,
                            Effect.asVoid,
                        );
                    return Overlay.of({
                        open: Effect.fnUntraced(function* <A, P, E>({ kind, result, content, props, resolve }: Spec<A, P, E>) {
                            const id = yield* Ref.getAndUpdate(counter, Number.increment);
                            const done = yield* Deferred.make<Option.Option<unknown>>();
                            const entry: LayerEntry = {
                                id,
                                kind,
                                open: true,
                                done,
                                draw: (h) =>
                                    content(h, {
                                        key: String(id),
                                        props,
                                        onEmit: (event) =>
                                            resolve(event).pipe(
                                                Option.map((value) => Outcome.Answered({ id, value })),
                                                Option.getOrUndefined,
                                            ),
                                    }),
                            };
                            yield* Effect.acquireRelease(
                                Effect.sync(() => {
                                    registry.update(Overlay.stack, Array.append(entry));
                                }),
                                () =>
                                    Effect.sync(() => {
                                        registry.update(
                                            Overlay.stack,
                                            Array.map((held) => (held.id === id ? { ...held, open: false } : held)),
                                        );
                                    }),
                            );
                            return yield* Deferred.await(done).pipe(Effect.flatMap(flow(Option.map(Schema.decodeUnknownEffect(result)), Effect.transposeOption)), Effect.orDie);
                        }, Effect.scoped),
                        resolve: Outcome.match({
                            Answered: ({ id, value }) => complete(id, Option.some(value)),
                            Dismissed: ({ id }) => complete(id, Option.none()),
                            Closed: ({ id }) =>
                                Effect.sync(() => {
                                    registry.update(
                                        Overlay.stack,
                                        Array.filter((held) => held.id !== id),
                                    );
                                }),
                        }),
                    });
                }),
            ),
        ),
        Layer.provideMerge(Toaster.layer),
    );

    static readonly page = ({ tag, mode, styles }: { readonly tag: `${string}-${string}`; readonly mode: ShadowRootMode; readonly styles: readonly string[] }) =>
        Layer.mergeAll(
            BrowserHost.defineElement(tag, Overlay.Host, { props: {}, shadow: { mode, styles } }),
            Layer.effectDiscard(
                Effect.acquireRelease(
                    Effect.sync(() => {
                        const element = document.createElement(tag);
                        element.style.setProperty('all', 'initial', 'important');
                        document.documentElement.append(element);
                        return element;
                    }),
                    (element) =>
                        Effect.sync(() => {
                            element.remove();
                        }),
                ),
            ),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const answered = <A>({ value }: { readonly value: A }) => Option.some(value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
