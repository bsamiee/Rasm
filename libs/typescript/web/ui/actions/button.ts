import { translate } from '@rasm/intl/translate';
import { Hold } from '@rasm/web-interaction/pointer/hold';
import { isVirtualPress } from '@rasm/web-interaction/pointer/virtual-press';
import { formatForAria, type RegisterableHotkey } from '@tanstack/hotkeys';
import { Cause, Clock, Duration, Effect, MutableRef, Option, Predicate, Queue, Schema, SchemaGetter, Stream } from 'effect';
import { AsyncResult, Atom, type AtomRegistry } from 'effect/reactivity';
import { Mount, UiAtom, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, type ButtonElement } from 'effect/ui/kit';
import { Announcer } from '#/announcer';
import { decorate, type StyleOptions } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { succeeded: 'Done', failed: 'That did not work', hold: 'Hold to confirm' },
    {
        ar: { succeeded: 'تم', failed: 'لم ينجح ذلك', hold: 'اضغط مطولًا للتأكيد' },
        fa: { succeeded: 'انجام شد', failed: 'انجام نشد', hold: 'برای تأیید نگه دارید' },
    },
);

const readingTime = { minimum: Duration.seconds(1), perCharacter: Duration.millis(60) };

// --- [TYPES] ---------------------------------------------------------------------------

type Run = Effect.Effect<unknown, string>;

type Result = AsyncResult.AsyncResult<unknown, string>;

interface ActionBase<Msg, R> extends ListItem<Msg, R> {
    readonly id?: string | undefined;
    readonly tone?: StyleOptions['tone'];
    readonly group?: string | { readonly label: string; readonly choice: 'one' | 'none-or-one' } | undefined;
    readonly keywords?: readonly string[] | undefined;
    readonly shortcut?: RegisterableHotkey | undefined;
    readonly checked?: boolean | undefined;
    readonly result?: AsyncResult.AsyncResult<string | void, string> | undefined;
    readonly hold?: { readonly for: Duration.Input; readonly instead: Msg } | undefined;
    readonly collapse?: 'label' | 'icon' | 'menu' | undefined;
}

type ActionButton<Msg, R = never> = ActionBase<Msg, R> &
    (
        | { readonly message?: Msg | undefined; readonly href?: undefined; readonly effect?: undefined; readonly part?: undefined }
        | { readonly href: string; readonly message?: undefined; readonly effect?: undefined; readonly part?: undefined }
        | { readonly id: string; readonly effect: Run; readonly message?: undefined; readonly href?: undefined; readonly part?: undefined }
        | { readonly part: (button: ButtonElement<Msg, R>) => ButtonElement<Msg, R>; readonly message?: undefined; readonly href?: undefined; readonly effect?: undefined }
    );

type LinkElement<Msg, R = never> = Html.Element<Msg, R, Html.EventsOf<'a'>, HTMLAnchorElement, 'a'>;

interface ButtonOptions<Element> extends StyleOptions {
    readonly key?: string | undefined;
    readonly element?: Element | undefined;
    readonly type?: 'submit' | 'reset' | undefined;
    readonly shape?: 'square' | undefined;
}

const defineOpaque = <A>(is: (value: unknown) => value is A) => Schema.declare(is).pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'an action comes from the view that draws it'), encode: SchemaGetter.succeed(null) }));

const isRun = (value: unknown): value is Run => Effect.isEffect(value);

const isResult = (value: unknown): value is Result => AsyncResult.isAsyncResult(value);

const isLink = <Msg, R>(element: ButtonElement<Msg, R> | LinkElement<Msg, R>): element is LinkElement<Msg, R> => element.tag === 'a';

// --- [RUNS] ----------------------------------------------------------------------------

const runAtoms: (id: string) => Atom.Writable<Result, Run> = Atom.family((id: string) => {
    const latest = Atom.fn((run: Run) => Effect.scoped(Effect.andThen(Atom.mount(runAtoms(id)), run)));
    return Atom.writable(
        (get): Result => get(latest),
        (context, run: Run) => (context.get(latest).waiting ? undefined : context.set(latest, run)),
    );
});

const runs = UiAtom.family(runAtoms, { name: 'ActionRuns' });

const announce = (announcement: Parameters<typeof Announcer.say>[0]) => Effect.forkDetach(Announcer.say(announcement).effect);

const start = (id: string, run: Run, locale: Intl.Locale | undefined) => {
    const { succeeded, failed } = texts(locale);
    return runs.set(
        id,
        run.pipe(
            Effect.tap((value) => announce({ text: Predicate.isString(value) ? value : succeeded })),
            Effect.tapError((text) => announce({ text, urgent: true })),
            Effect.tapDefect((defect) => Effect.andThen(Effect.logError(defect), announce({ text: failed, urgent: true }))),
        ),
    );
};

// --- [OUTCOME] -------------------------------------------------------------------------

const ReadingTimer = Mount.make('ActionReadingTimer', { args: { characters: Schema.Int } }, (_node: HTMLElement, { characters }) => Effect.sleep(Duration.sum(readingTime.minimum, Duration.times(readingTime.perCharacter, characters))));

const formatResult = (result: Result, { succeeded, failed }: { readonly succeeded: string; readonly failed: string }): Option.Option<string> =>
    AsyncResult.match(result, {
        onInitial: () => Option.none(),
        onSuccess: ({ value }) => Option.some(Predicate.isString(value) ? value : succeeded),
        onFailure: ({ cause }) =>
            Cause.hasInterruptsOnly(cause)
                ? Option.none()
                : cause.pipe(
                      Cause.findErrorOption,
                      Option.getOrElse(() => failed),
                      Option.some,
                  ),
    });

const OutcomeMessage = UiSchema.TaggedEnum({ Settled: {}, Expired: { timestamp: Schema.Finite } });

const Outcome = Html.component({
    name: 'ActionOutcome',
    props: Schema.Struct({ result: defineOpaque(isResult), releasedAt: Schema.optionalKey(Schema.Finite), announces: Schema.optionalKey(Schema.Boolean) }),
    model: Schema.Struct({ expiredAt: Schema.Finite }),
    message: OutcomeMessage,
    reads: { locale: { provider: LocaleProvider, optional: true } },
    restore: false,
}).make({
    init: ({ props: { result } }) => ({ expiredAt: AsyncResult.isSuccess(result) ? result.timestamp : 0 }),
    onPropsChange: ({ result, announces = false }, previous) => (announces && previous.result.waiting && !result.waiting ? OutcomeMessage.Settled() : undefined),
    update: {
        Settled: ($) => $.run(...Option.toArray(formatResult($.props.result, texts($.reads.locale))).map((text) => Announcer.say({ text, urgent: AsyncResult.isFailure($.props.result) }))),
        Expired: ($, { timestamp }) => $.set({ expiredAt: timestamp }),
    },
    view: (h, { expiredAt }) => {
        const { result, releasedAt = 0 } = h.props;
        const labels = texts(h.reads.locale);
        const resultText = formatResult(result, labels);
        const states: readonly Option.Option<{ readonly name: 'waiting' | 'failure' | 'success' | 'hint'; readonly text?: string; readonly timestamp?: number }>[] = [
            result.waiting ? Option.some({ name: 'waiting' }) : Option.none(),
            AsyncResult.isFailure(result) ? Option.map(resultText, (text) => ({ name: 'failure', text })) : Option.none(),
            AsyncResult.isSuccess(result) && result.timestamp > expiredAt ? Option.map(resultText, (text) => ({ name: 'success', text, timestamp: result.timestamp })) : Option.none(),
            releasedAt > expiredAt ? Option.some({ name: 'hint', text: labels.hold, timestamp: releasedAt }) : Option.none(),
        ];
        const state = Option.getOrUndefined(Option.firstSomeOf(states));
        const drawText = (text: string, timestamp: number | undefined) => {
            const element = h.span.key(`${timestamp ?? text}`).attr('data-presence', 'added');
            return (timestamp === undefined ? element : element.onMount(ReadingTimer({ characters: text.length }).pipe(Mount.map(() => OutcomeMessage.Expired({ timestamp }))))).children(text);
        };
        return h.span.attrs({ part: 'outcome', 'data-outcome': state?.name, 'aria-hidden': state?.name === 'failure' ? undefined : 'true' }).children(...(state?.text === undefined ? [] : [' ', drawText(state.text, state.timestamp)]));
    },
});

// --- [RESPONSE] ------------------------------------------------------------------------

const PressEvent = UiSchema.TaggedEnum({ Confirmed: {}, Skipped: {}, Released: { timestamp: Schema.Finite } });

const PressOptions = Schema.Struct({ hold: Schema.optionalKey(Schema.Duration), disabled: Schema.Boolean, waiting: Schema.Boolean });

const toHoldOptions = ({ hold, disabled }: (typeof PressOptions)['Type']): (typeof Hold.Args)['Type'] => ({ delay: hold, disabled: disabled || hold === undefined });

const Presses = Mount.makeStream('ActionPresses', { args: PressOptions }, (node: HTMLElement, args, changes) =>
    Stream.callback<typeof PressEvent.Type>(
        Effect.fnUntraced(function* (queue) {
            const signal = yield* Effect.abortSignal;
            const clock = yield* Clock.Clock;
            const options = MutableRef.make(args);
            const isPressed = MutableRef.make(false);
            const control = node.closest<HTMLElement>('button, a, [role^="menuitem"], [role="option"]') ?? node;
            const readClick = () => {
                const incomplete = MutableRef.getAndSet(isPressed, false) ? PressEvent.Released({ timestamp: clock.currentTimeMillisUnsafe() }) : PressEvent.Skipped();
                return MutableRef.get(options).hold === undefined ? PressEvent.Confirmed() : incomplete;
            };
            const update = (next: (typeof PressOptions)['Type']) => {
                MutableRef.set(options, next);
                control.toggleAttribute('data-busy', next.waiting);
                control.ariaBusy = next.waiting ? 'true' : null;
                return toHoldOptions(next);
            };
            control.addEventListener(
                'pointerdown',
                (event) => {
                    MutableRef.set(isPressed, !isVirtualPress(event));
                },
                { capture: true, signal },
            );
            control.addEventListener(
                'keydown',
                ({ key }) => {
                    MutableRef.set(isPressed, key === ' ');
                },
                { capture: true, signal },
            );
            control.addEventListener(
                'click',
                () => {
                    Queue.offerAllUnsafe(queue, MutableRef.get(options).disabled ? [] : [readClick()]);
                },
                { signal },
            );
            yield* Hold.stream(control, toHoldOptions(args), Stream.map(changes, update)).pipe(
                Stream.runForEach((event) =>
                    Effect.sync(() => {
                        MutableRef.update(isPressed, (current) => current && event._tag !== 'Held' && event._tag !== 'Cancelled');
                        Queue.offerAllUnsafe(queue, event._tag === 'Held' ? [PressEvent.Confirmed()] : []);
                    }),
                ),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    ),
);

const Response = Html.component({
    name: 'ActionResponse',
    props: Schema.Struct({ id: Schema.String, run: Schema.optionalKey(defineOpaque(isRun)), hold: Schema.optionalKey(Schema.Duration), disabled: Schema.optionalKey(Schema.Boolean), interactive: Schema.optionalKey(Schema.Boolean) }),
    model: Schema.Struct({ releasedAt: Schema.Finite }),
    message: PressEvent,
    events: PressEvent,
    reads: { result: { provider: runs, select: (_model, { id }) => id }, locale: { provider: LocaleProvider, optional: true } },
    restore: false,
}).make({
    init: () => ({ releasedAt: 0 }),
    update: { Confirmed: ($, event) => ($.props.run === undefined ? $.emit(event) : $.run(start($.props.id, $.props.run, $.reads.locale))), Skipped: ($, event) => $.emit(event), Released: ($, { timestamp }) => $.set({ releasedAt: timestamp }) },
    view: (h, { releasedAt }) => {
        const { hold, disabled = false, interactive = true } = h.props;
        const { result } = h.reads;
        const element = h.span.attr('part', 'response');
        return (interactive ? element.onMount(Presses({ disabled, waiting: result.waiting, ...(hold !== undefined && { hold }) })) : element).children(Outcome(h, { props: { result, releasedAt } }));
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

function draw<Msg, R = never>(h: Html.H<Msg>, action: ActionButton<Msg, R> & { readonly href: string } & ButtonOptions<LinkElement<Msg, R>>): LinkElement<Msg, R>;
function draw<Msg, R = never>(h: Html.H<Msg>, action: ActionButton<Msg, R> & { readonly effect?: undefined; readonly hold?: undefined } & ButtonOptions<ButtonElement<Msg, R>>): ButtonElement<Msg, R>;
function draw<Msg, R = never>(h: Html.H<Msg>, action: ActionButton<Msg, R> & ButtonOptions<ButtonElement<Msg, R> | LinkElement<Msg, R>>): ButtonElement<Msg, R | AtomRegistry.AtomRegistry>;
function draw<Msg>(h: Html.H<Msg>, { key, element, type, shape, size, tone, variant, density, scheme, ...action }: ActionButton<Msg, unknown> & ButtonOptions<ButtonElement<Msg, unknown> | LinkElement<Msg, unknown>>): unknown {
    const { id = action.label, checked, disabled = false, hold, result, shortcut, href, message, effect, part } = action;
    const instance = key ?? `${id} ${action.label}`;
    const styles = { size, tone, variant, density, scheme, shape };
    const isWaiting = result?.waiting === true;
    const isDisabled = disabled !== false || isWaiting;
    const label = shape === 'square' ? h.span.attr('data-visually-hidden', '') : h.span;
    const outcome = result === undefined ? undefined : Outcome(h, { key: instance, props: { result, announces: true } });
    const attributes = { 'aria-keyshortcuts': shortcut === undefined ? undefined : formatForAria(shortcut) };
    const drawLink = (address: string) =>
        ListItem(h, action, decorate(element !== undefined && isLink(element) ? element : h.a, 'button', styles), label)
            .attrs({ ...attributes, ...(disabled === false ? { href: address } : { role: 'link', ...(element === undefined && { tabindex: '0' }) }) })
            .children(outcome);
    const drawButton = () => {
        const base = element === undefined || isLink(element) ? h.button : element;
        const response =
            effect === undefined && hold === undefined
                ? undefined
                : Response(h, {
                      key: instance,
                      props: { id, disabled: isDisabled, ...(effect !== undefined && { run: effect }), ...(hold !== undefined && { hold: Duration.fromInputUnsafe(hold.for) }) },
                      onEmit: { Confirmed: () => message, Skipped: () => hold?.instead, Released: () => undefined },
                  });
        const content = ListItem(h, action, decorate(part === undefined ? base : part(base), 'button', styles), label)
            .attrs({ ...attributes, 'aria-busy': isWaiting ? 'true' : undefined, 'data-hold': hold === undefined ? undefined : '', ...(checked !== undefined && { 'aria-pressed': `${checked}`, 'data-pressed': checked ? '' : undefined }) })
            .children(outcome, response);
        return Button(h, { element: content, props: { disabled: isDisabled, focusableWhenDisabled: true, type }, onPress: hold === undefined ? message : undefined });
    };
    return href === undefined ? drawButton() : drawLink(href);
}

const ActionButton = Object.assign(draw, { Outcome, Response, runs, start });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ActionButton };
