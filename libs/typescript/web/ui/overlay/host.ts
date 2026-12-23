import { Array, Context, Deferred, Effect, Exit, flow, Function, Layer, Number, Option, Predicate, Ref, Result, Schema } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Command, type Component, UiAtom, UiSchema, Validation, type View } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { AlertDialog, Button, Dialog, Drawer, DrawerSwipeDirection, fieldValidationProps, Form, Input, Popover, PopoverProps, ToastProvider, ToasterRelay } from 'effect/ui/kit';
import { BoundedCache } from '#/cache';
import { FormField } from '#/form/field';
import { Messages } from '#/messages';

// --- [VALUES] --------------------------------------------------------------------------

const REGEX_CACHE_LIMIT = 32;

// --- [TYPES] ---------------------------------------------------------------------------

type Spec<A, P, E> = { readonly kind: (typeof Kind)['Type']; readonly result: Schema.Codec<A, unknown>; readonly content: Component.Mountable<P, E, AtomRegistry.AtomRegistry>; readonly props: P; readonly resolve: (event: E) => Option.Option<A> };

type LayerEntry = Pick<Spec<unknown, unknown, unknown>, 'kind'> & { readonly id: number; readonly open: boolean; readonly done: Deferred.Deferred<Option.Option<unknown>>; readonly draw: (h: Html.H<(typeof Outcome)['Type']>) => View.Child<(typeof Outcome)['Type'], AtomRegistry.AtomRegistry> };

const OptStr = Schema.optionalKey(Schema.String);

const LengthRule = Schema.optionalKey(Schema.Struct({ length: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)), message: OptStr }));

const Titled = { title: Schema.String, description: OptStr };

const Kind = Schema.TaggedUnion({ Dialog: Titled, Alert: Titled, Drawer: { ...Titled, edge: DrawerSwipeDirection }, Popover: { anchor: PopoverProps.fields.anchor.schema, side: PopoverProps.fields.side.schema, align: PopoverProps.fields.align.schema, sideOffset: PopoverProps.fields.sideOffset } });

const Outcome = UiSchema.TaggedEnum({ Answered: { id: Schema.Int, value: Schema.Unknown }, Dismissed: { id: Schema.Int }, Closed: { id: Schema.Int } });

const ConfirmProps = Schema.Struct({ body: OptStr, accept: Schema.String, reject: Schema.String, destructive: Schema.optionalKey(Schema.Boolean) });

const PromptProps = Schema.Struct({ label: Schema.String, submit: Schema.String, reject: Schema.String, placeholder: OptStr, initial: OptStr, required: OptStr, minLength: LengthRule, maxLength: LengthRule, pattern: Schema.optionalKey(Schema.Struct({ source: Schema.String, flags: OptStr, message: OptStr })) });

const ChooseProps = Schema.Struct({ items: Schema.NonEmptyArray(Schema.Struct({ label: Schema.String, description: OptStr, disabled: Schema.optionalKey(Schema.Boolean) })) });

const ConfirmArgs = Schema.Struct({ title: Schema.String, ...ConfirmProps.fields });

const PromptArgs = Schema.Struct({ title: Schema.String, ...PromptProps.fields });

const ChooseArgs = Schema.Struct({ title: Schema.String, ...ChooseProps.fields });

class OverlayComplete extends Command.Service<OverlayComplete>()('@rasm/web-ui/overlay/host/Complete', { args: { outcome: Outcome } }) {}

class OverlayConfirm extends Command.Service<OverlayConfirm>()('@rasm/web-ui/overlay/host/Confirm', { args: ConfirmArgs, success: Schema.Boolean }) {
    static override readonly args = ConfirmArgs;
    static readonly #Message = UiSchema.TaggedEnum({ Answered: { value: OverlayConfirm.success } });
    static readonly #content = Html.component({ name: 'Confirm', props: ConfirmProps, model: Schema.Null, message: OverlayConfirm.#Message, events: OverlayConfirm.#Message }).make({
        init: () => null,
        update: ($, answer) => $.emit(answer),
        view: (h) => actionsRow(h, { reject: h.props.reject, onReject: OverlayConfirm.#Message.Answered({ value: false }), accept: h.props.accept, onAccept: OverlayConfirm.#Message.Answered({ value: true }), destructive: h.props.destructive === true }),
    });
    static readonly open = (args: Command.ArgsOf<typeof ConfirmArgs>): Effect.Effect<boolean, never, Overlay> =>
        overlayCommand({
            spec: ({ title, ...a }: Command.ArgsOf<typeof ConfirmArgs>) => ({ kind: Kind.cases.Alert.make({ title, ...(a.body !== undefined && { description: a.body }) }), result: OverlayConfirm.success, content: OverlayConfirm.#content, props: a, resolve: ({ value }) => Option.some(value) }),
            finish: Option.getOrElse(() => false),
        })(args);
}

class OverlayPrompt extends Command.Service<OverlayPrompt>()('@rasm/web-ui/overlay/host/Prompt', { args: PromptArgs, success: Schema.Option(Schema.String) }) {
    static override readonly args = PromptArgs;
    static readonly #Message = UiSchema.TaggedEnum({ Edited: { value: Schema.String }, Submitted: {}, Answered: { value: OverlayPrompt.success } });
    static readonly #content = Html.component({ name: 'Prompt', props: PromptProps, model: Validation.make({ value: {} }).State, message: OverlayPrompt.#Message, events: OverlayPrompt.#Message.cases.Answered }).make({
        init: ($) => promptValidator($.props).init({ value: $.props.initial ?? '' }),
        update: ($, message) => {
            const v = promptValidator($.props);
            return OverlayPrompt.#Message.match(message, {
                Edited: ({ value }) => v.change($.model, 'value', value),
                Submitted: () => {
                    const tried = v.submit($.model);
                    return Option.match(v.validate(tried).value, { onNone: () => tried, onSome: ({ value }) => $.emit(OverlayPrompt.#Message.Answered({ value: Option.some(value) })) });
                },
                Answered: (answer) => $.emit(answer),
            });
        },
        view: (h, model) => {
            const field = promptValidator(h.props).validate(model).fields.value;
            const { label, placeholder, reject, submit } = h.props;
            return Form(h, {
                onEmit: { Submitted: () => OverlayPrompt.#Message.Submitted() },
                view: (form) =>
                    form
                        .root(h.form)
                        .children(
                            FormField.Parts(h, {
                                key: 'value',
                                props: { label, filled: fieldValidationProps(field).filled, errors: Predicate.isTagged(field, 'Invalid') ? field.errors : [] },
                                view: (p) =>
                                    p
                                        .root(h.div)
                                        .children(
                                            p.label(h.label),
                                            p.error(h.div)?.children(p.errors.map((e) => h.p.key(e).children(e))),
                                            Input(h, { element: p.control(h.input).attrs({ type: 'text', placeholder, autofocus: '' }), props: { value: field.value, disabled: p.disabled }, onUpdate: OverlayPrompt.#Message.Edited }),
                                        ),
                            }),
                            actionsRow(h, { reject, onReject: OverlayPrompt.#Message.Answered({ value: Option.none() }), accept: submit }),
                        ),
            });
        },
    });
    static readonly open = (args: Command.ArgsOf<typeof PromptArgs>): Effect.Effect<Option.Option<string>, never, Overlay> =>
        overlayCommand({ spec: ({ title, ...field }: Command.ArgsOf<typeof PromptArgs>) => ({ kind: Kind.cases.Dialog.make({ title }), result: Schema.String, content: OverlayPrompt.#content, props: field, resolve: ({ value }) => value }), finish: Function.identity })(args);
}

class OverlayChoose extends Command.Service<OverlayChoose>()('@rasm/web-ui/overlay/host/Choose', { args: ChooseArgs, success: Schema.Option(Schema.Int) }) {
    static override readonly args = ChooseArgs;
    static readonly #Message = UiSchema.TaggedEnum({ Answered: { value: Schema.Int } });
    static readonly #content = Html.component({ name: 'Choose', props: ChooseProps, model: Schema.Null, message: OverlayChoose.#Message, events: OverlayChoose.#Message }).make({
        init: () => null,
        update: ($, answer) => $.emit(answer),
        view: (h) => {
            const first = Array.findFirstIndex(h.props.items, ({ disabled }) => disabled !== true).pipe(Option.getOrElse(() => -1));
            return h.ul
                .attr('data-overlay-choices', '')
                .children(
                    h.props.items.map(({ label, description, disabled = false }, i) =>
                        h.li
                            .key(`${i}`)
                            .children(
                                Button(h, { element: h.button.attr('autofocus', i === first ? '' : undefined), props: { disabled }, onPress: OverlayChoose.#Message.Answered({ value: i }) }).children(label, description === undefined ? undefined : h.span.attr('data-overlay-choice-description', '').children(description)),
                            ),
                    ),
                );
        },
    });
    static readonly open = (args: Command.ArgsOf<typeof ChooseArgs>): Effect.Effect<Option.Option<number>, never, Overlay> =>
        overlayCommand({ spec: ({ title, ...listing }: Command.ArgsOf<typeof ChooseArgs>) => ({ kind: Kind.cases.Dialog.make({ title }), result: Schema.Int, content: OverlayChoose.#content, props: listing, resolve: ({ value }) => Option.some(value) }), finish: Function.identity })(args);
}

class Overlay extends Context.Service<Overlay, { readonly open: <A, P, E>(spec: Spec<A, P, E>) => Effect.Effect<Option.Option<A>>; readonly resolve: (outcome: (typeof Outcome)['Type']) => Effect.Effect<void> }>()('@rasm/web-ui/overlay/host/Overlay') {
    static readonly Kind = Kind;
    static readonly Outcome = Outcome;
    static readonly command = <Args, A, P, E, Out>(options: { readonly spec: (args: Args) => Spec<A, P, E>; readonly finish: (result: Option.Option<A>) => Out }) => overlayCommand(options);
    static readonly stack = Atom.make<readonly LayerEntry[]>([]).pipe(Atom.keepAlive);
    static readonly atom = UiAtom.share(Overlay.stack, { name: 'Overlay' });

    static readonly make = Effect.gen(function* () {
        const registry = yield* AtomRegistry.AtomRegistry;
        const counter = yield* Ref.make(0);
        const mutate = (change: (layers: readonly LayerEntry[]) => readonly LayerEntry[]) => Effect.sync(() => registry.update(Overlay.stack, change));
        const complete = (id: number, outcome: Option.Option<unknown>) => Effect.sync(() => Array.findFirst(registry.get(Overlay.stack), (held) => held.id === id)).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: ({ done }) => Deferred.succeed(done, outcome).pipe(Effect.asVoid) })));
        const resolve = Outcome.match({ Answered: ({ id, value }) => complete(id, Option.some(value)), Dismissed: ({ id }) => complete(id, Option.none()), Closed: ({ id }) => mutate(Array.filter((held) => held.id !== id)) });
        const open = Effect.fnUntraced(function* <A, P, E>({ kind, result, content, props, resolve: answer }: Spec<A, P, E>) {
            const id = yield* Ref.getAndUpdate(counter, Number.increment);
            const done = yield* Deferred.make<Option.Option<unknown>>();
            const entry: LayerEntry = { id, kind, open: true, done, draw: (h) => content(h, { key: String(id), props, onEmit: (event) => Option.map(answer(event), (value) => Outcome.Answered({ id, value })).pipe(Option.getOrUndefined) }) };
            yield* Effect.acquireRelease(mutate(Array.append(entry)), (_, exit) => (Exit.isFailure(exit) ? mutate(Array.filter((held) => held.id !== id)) : mutate(Array.map((held) => (held.id === id ? { ...held, open: false } : held)))));
            return yield* Deferred.await(done).pipe(Effect.flatMap(flow(Option.map(Schema.decodeUnknownEffect(result)), Effect.transposeOption)), Effect.orDie);
        }, Effect.scoped);
        const context = Context.make(Overlay, { open, resolve });
        const provide = Effect.provideContext(context);
        return context.pipe(
            Context.add(OverlayComplete, ({ outcome }) => resolve(outcome)),
            Context.add(OverlayConfirm, flow(OverlayConfirm.open, provide)),
            Context.add(OverlayPrompt, flow(OverlayPrompt.open, provide)),
            Context.add(OverlayChoose, flow(OverlayChoose.open, provide)),
        );
    });

    static readonly #toast = (h: Html.H<(typeof Outcome)['Type']>, t: Component.Headless.Parts<typeof ToastProvider>, close: string) => (toast: Component.Headless.Parts<typeof ToastProvider>['toasts'][number]) =>
        t
            .root({ element: h.div.key(toast.id).attrs({ 'data-overlay-toast': '', 'data-surface': 'elevated' }), toast })
            .children(
                t.content({ element: h.div.attr('data-overlay-toast-content', ''), toast }).children(t.title({ element: h.p.attr('data-overlay-toast-title', ''), toast }).children(toast.title), t.description({ element: h.p.attr('data-overlay-toast-description', ''), toast }).children(toast.description)),
                t.close({ element: h.button.attr('data-overlay-close', ''), toast }).children(close),
            );

    static readonly Host = Html.component({ name: 'Overlay', model: Schema.Null, message: Outcome, reads: { layers: Overlay.atom, locale: { provider: Messages.Locale, optional: true } } }).make({
        init: () => null,
        update: ($, outcome) => $.run(OverlayComplete.make({ outcome })),
        view: (h) =>
            ToastProvider(h, {
                view: (t) =>
                    h.div.attr('data-overlay', '').children(
                        ToasterRelay(h, {}),
                        t
                            .viewport(h.div.attr('data-overlay-toasts', ''))
                            .attr('role', 'log')
                            .children(t.toasts.map(Overlay.#toast(h, t, Messages.builtin(h.reads.locale).close))),
                        h.reads.layers.map((e) => Overlay.#surface(h, e)),
                    ),
            }),
    });

    static readonly page = Effect.fnUntraced(function* ({ tag, mode, styles, document }: { readonly tag: `${string}-${string}`; readonly mode: ShadowRootMode; readonly styles: readonly string[]; readonly document?: Document | undefined }) {
        yield* Layer.build(BrowserHost.defineElement(tag, Overlay.Host, { props: {}, shadow: { mode, styles }, document }));
        yield* Option.fromNullishOr(document ?? globalThis.document).pipe(
            Option.match({
                onNone: () => Effect.void,
                onSome: (doc) =>
                    Effect.acquireRelease(
                        Effect.sync(() => {
                            const el = doc.createElement(tag);
                            el.style.setProperty('all', 'initial', 'important');
                            doc.documentElement.append(el);
                            return el;
                        }),
                        (el) => Effect.sync(() => el.remove()),
                    ),
            }),
        );
    });

    static readonly #surface = (h: Html.H<(typeof Outcome)['Type']>, { id, open, kind, draw }: LayerEntry) => {
        const key = String(id);
        const popup = h.div.attrs({ 'data-overlay-popup': '', 'data-surface': 'elevated' });
        const close = { RequestedClose: () => Outcome.Dismissed({ id }), RequestedOpen: () => undefined, Settled: ({ open: shown }: { readonly open: boolean }) => (shown ? undefined : Outcome.Closed({ id })) };
        const framed = (parts: Pick<Component.Headless.Parts<typeof Dialog>, 'title' | 'description'>, { title, description }: { readonly title: string; readonly description?: string | undefined }) => [
            parts.title(h.h2.attr('data-overlay-title', '')).children(title),
            description === undefined ? undefined : parts.description(h.p.attr('data-overlay-description', '')).children(description),
            draw(h),
        ];
        const shell = (d: Pick<Component.Headless.Parts<typeof Dialog>, 'portal' | 'backdrop' | 'viewport' | 'popup'>, body: View.Input<(typeof Outcome)['Type'], AtomRegistry.AtomRegistry>) =>
            h.div.children(d.portal(h.div)?.children(d.backdrop(h.div.attr('data-overlay-backdrop', '')), d.viewport(h.div.attr('data-overlay-viewport', '')).children(d.popup(popup).children(body))));
        const centered = (modal: typeof AlertDialog, labels: { readonly title: string; readonly description?: string | undefined }) => modal(h, { key, props: { open }, onEmit: close, view: (d) => shell(d, framed(d, labels)) });
        return Kind.match(kind, {
            Dialog: (labels) => centered(Dialog, labels),
            Alert: (labels) => centered(AlertDialog, labels),
            Drawer: ({ edge, ...labels }) => Drawer(h, { key, props: { open, swipeDirection: edge }, onEmit: { ...close, Snapped: () => undefined }, view: (d) => shell(d, d.content(h.div).children(framed(d, labels))) }),
            Popover: ({ anchor, side, align, sideOffset }) => Popover(h, { key, props: { open, anchor, side, align, sideOffset }, onEmit: close, view: (p) => h.div.children(p.portal(h.div)?.children(p.positioner(h.div).children(p.popup(popup).children(draw(h))))) }),
        });
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const compilePattern = BoundedCache.make(REGEX_CACHE_LIMIT, (flags: string) => BoundedCache.make(REGEX_CACHE_LIMIT, (source: string) => Result.getSuccess(Result.try(() => new RegExp(source, flags)))));

const promptValidator = Function.memoize(({ required, minLength, maxLength, pattern }: (typeof PromptProps)['Type']) =>
    Validation.make({
        value: {
            required,
            rules: [
                ...Array.fromNullishOr(minLength).map(({ length, message }) => Validation.Rule.minLength(length, message)),
                ...Array.fromNullishOr(maxLength).map(({ length, message }) => Validation.Rule.maxLength(length, message)),
                ...Array.fromNullishOr(pattern).flatMap((p) =>
                    compilePattern(p.flags ?? 'u')(p.source).pipe(
                        Option.map((compiled) => Validation.Rule.pattern(compiled, p.message)),
                        Option.toArray,
                    ),
                ),
            ],
        },
    }),
);

const actionsRow = <M>(h: Html.H<M>, o: { readonly reject: string; readonly onReject: M; readonly accept: string; readonly onAccept?: M | undefined; readonly destructive?: boolean | undefined }) =>
    h.div
        .attr('data-overlay-actions', '')
        .children(
            Button(h, { element: h.button.attrs({ 'data-overlay-reject': '', autofocus: o.destructive === true ? '' : undefined }), onPress: o.onReject }).children(o.reject),
            Button(h, { element: h.button.attrs({ 'data-overlay-accept': '', autofocus: o.destructive === false ? '' : undefined }), props: o.onAccept === undefined ? { type: 'submit' } : undefined, onPress: o.onAccept }).children(o.accept),
        );

const overlayCommand =
    <Args, A, P, E, Out>({ spec, finish }: { readonly spec: (args: Args) => Spec<A, P, E>; readonly finish: (result: Option.Option<A>) => Out }) =>
    (args: Args): Effect.Effect<Out, never, Overlay> =>
        Overlay.use((overlay) => overlay.open(spec(args))).pipe(Effect.map(finish));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay, OverlayChoose, OverlayComplete, OverlayConfirm, OverlayPrompt };
