import { Locale } from '@rasm/format/locale';
import { translate } from '@rasm/format/translate';
import { Drag } from '@rasm/web-motion/gestures/drag';
import { Snap } from '@rasm/web-motion/gestures/snap';
import { Presence } from '@rasm/web-motion/presence';
import { Array, Cause, Clock, Data, Duration, Effect, Option, Predicate, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Atom, AtomRegistry } from 'effect/reactivity';
import { Component, Mount, Subscription, UiAtom, UiSchema, View } from 'effect/ui';
import { Html, HtmlSubscription } from 'effect/ui/html';
import { Button, DirectionProvider, Progress, ToastProvider, VirtualKeyboard } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const READING = { least: Duration.seconds(4), perCharacter: Duration.millis(60) };

const FINGER = 44;

const HISTORY = 100;

// --- [TYPES] ---------------------------------------------------------------------------

interface Toast<A = never> {
    readonly id?: string | undefined;
    readonly label: string;
    readonly description?: string | undefined;
    readonly tone?: StyleOptions['tone'];
    readonly leading?: (<Msg>(h: Html.H<Msg>) => View.Input<Msg>) | undefined;
    readonly details?: string | undefined;
    readonly progress?: number | null | undefined;
    readonly actions?: readonly { readonly label: string; readonly value: A }[] | undefined;
    readonly dismissible?: boolean | undefined;
    readonly duration?: Duration.Input | undefined;
}

interface Post extends Toast<unknown> {
    readonly retries?: boolean | undefined;
}

type Stage = Omit<Toast, 'id' | 'actions'>;

const Ending = Schema.Union([Schema.Struct({ by: Schema.Literal('action'), index: Schema.Int }), Schema.Struct({ by: Schema.Literal('swipe'), toward: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }) }), Schema.Struct({ by: Schema.Literals(['close', 'escape', 'time', 'program']) })]);

interface Entry extends Post {
    readonly id: string;
    readonly key: number;
    readonly posted: number;
    readonly spent: Duration.Duration;
    readonly ending?: typeof Ending.Type | undefined;
}

type Change = Data.TaggedEnum<{ Posted: { readonly toast: Post & { readonly id: string }; readonly opens: boolean }; Ended: { readonly where: Partial<Pick<Entry, 'id' | 'key'>>; readonly ending: typeof Ending.Type }; Advanced: { readonly runs: readonly string[]; readonly elapsed: Duration.Duration } }>;

const Change = Data.taggedEnum<Change>();

const Props = Schema.Struct({ place: Schema.optionalKey(Schema.Struct({ block: Schema.optionalKey(Schema.Literals(['start', 'end'])), inline: Schema.optionalKey(Schema.Literals(['start', 'center', 'end'])) })), limit: Schema.optionalKey(Schema.Int) });

const Message = UiSchema.TaggedEnum({ Ended: { key: Schema.Int, ending: Ending }, Swiped: { key: Schema.Int, event: Drag.Event }, Focused: { focused: Schema.Boolean }, Shown: { visible: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate(
    'en',
    { toasts: 'Notifications', success: 'Success', warning: 'Warning', danger: 'Error', details: 'Details' },
    { ar: { toasts: 'الإشعارات', success: 'نجاح', warning: 'تحذير', danger: 'خطأ', details: 'التفاصيل' }, fa: { toasts: 'اعلان‌ها', success: 'موفق', warning: 'هشدار', danger: 'خطا', details: 'جزئیات' } },
);

const isNamed = Schema.is(Schema.Literals(['success', 'warning', 'danger']));

const wordOf = ({ tone }: Toast<unknown>, text: ReturnType<typeof texts>) => (isNamed(tone) ? `${text[tone]}: ` : undefined);

const isOpen = ({ ending, retries = false }: Entry) => ending === undefined || (retries && ending.by === 'action');

const runOf = ({ key, posted }: Entry) => `${key}.${posted}`;

const lifetime = ({ label, description = '', tone, details, progress, actions = [], duration }: Entry) => {
    const stays = tone === 'warning' || tone === 'danger' || details !== undefined || progress !== undefined || actions.length > 0;
    return Duration.fromInputUnsafe(duration ?? (stays ? Duration.infinity : Duration.max(READING.least, Duration.times(READING.perCharacter, label.length + description.length))));
};

const step = (toasts: readonly Entry[]) =>
    Change.$match({
        Posted: ({ toast, opens }): readonly Entry[] => {
            const held = toasts.find((entry) => entry.id === toast.id && isOpen(entry));
            const over = new Set(toasts.filter((entry) => !isOpen(entry)).slice(HISTORY));
            const goesOn = held?.progress !== undefined && toast.progress !== undefined;
            const opened = opens ? [{ ...toast, key: (toasts[0]?.key ?? 0) + 1, posted: 0, spent: Duration.zero }] : [];
            return held === undefined ? [...opened, ...toasts.filter((entry) => !over.has(entry))] : toasts.map((entry) => (entry === held ? { ...toast, key: held.key, posted: held.posted + (goesOn ? 0 : 1), spent: Duration.zero } : entry));
        },
        Ended: ({ where, ending }) => toasts.map((entry) => (isOpen(entry) && Struct.keys(where).every((field) => entry[field] === where[field]) ? { ...entry, ending } : entry)),
        Advanced: ({ runs, elapsed }) =>
            toasts.map((entry) => {
                const spent = Duration.sum(entry.spent, elapsed);
                return runs.includes(runOf(entry)) ? { ...entry, spent, ...(Duration.isGreaterThanOrEqualTo(spent, lifetime(entry)) && { ending: { by: 'time' as const } }) } : entry;
            }),
    });

const entries: UiAtom.Writable<'Toasts', readonly Entry[], Change> = UiAtom.share(
    Atom.writable(
        (): readonly Entry[] => [],
        (context, change: Change) => context.setSelf(step(context.get(entries.atom))(change)),
    ).pipe(Atom.keepAlive),
    { name: 'Toasts' },
);

const post = (toast: Post, opens = true) =>
    AtomRegistry.AtomRegistry.useSync((registry) =>
        registry.modify(entries.atom, (held) => {
            const id = toast.id ?? `toast-${(held[0]?.key ?? 0) + 1}`;
            return [id, Change.Posted({ toast: { ...toast, id }, opens })];
        }),
    );

const add = (toast: Toast) => post(toast);

const close = (id?: string) => AtomRegistry.AtomRegistry.useSync((registry) => registry.set(entries.atom, Change.Ended({ where: id === undefined ? {} : { id }, ending: { by: 'program' } })));

const ended = (id: string) =>
    Atom.toStream(entries.atom).pipe(
        Stream.map((held) => held.find((entry) => entry.id === id)?.ending),
        Stream.filter(Predicate.isNotUndefined),
        Stream.runHead,
        Effect.flatMap(Effect.fromOption),
        Effect.orDie,
    );

const ask = Effect.fnUntraced(function* <A>(toast: Toast<A>) {
    const id = yield* Effect.acquireRelease(post(toast), close);
    const ending = yield* ended(id);
    return ending.by === 'action' ? { by: ending.by, value: Option.getOrThrow(Array.get(toast.actions ?? [], ending.index)).value } : ending;
}, Effect.scoped);

const track =
    <A, E>(stages: { readonly id?: string | undefined; readonly running: Stage; readonly progress?: Stream.Stream<number> | undefined; readonly success: (value: A) => Stage | undefined; readonly failure: (error: E) => Stage | undefined; readonly cancel?: string | undefined; readonly retry?: string | undefined }) =>
    <R>(self: Effect.Effect<A, E, R>): Effect.Effect<A, E, R | AtomRegistry.AtomRegistry> => {
        const { running, progress = Stream.empty, success, failure, cancel, retry } = stages;
        const offer = (label: string | undefined) => Array.fromNullishOr(label).map((held) => ({ label: held, value: undefined }));
        const started = { progress: null, ...running, id: stages.id, actions: offer(cancel) };
        return Effect.flatMap(post(started), (id) =>
            self.pipe(
                Effect.raceFirst(Effect.flatMap(ended(id), ({ by }) => (by === 'action' ? Effect.interrupt : Effect.never))),
                Effect.raceFirst(
                    Effect.andThen(
                        Stream.runForEach(progress, (share) => post({ ...started, id, progress: share }, false)),
                        Effect.never,
                    ),
                ),
                Effect.tap((value) => UndefinedOr.match(success(value), { onUndefined: () => close(id), onDefined: (stage) => Effect.asVoid(post({ tone: 'success', ...stage, id }, false)) })),
                Effect.catch(
                    Effect.fnUntraced(function* (error: E) {
                        const stage = failure(error);
                        yield* stage === undefined ? close(id) : post({ tone: 'danger', ...stage, id, actions: offer(retry), retries: true });
                        const ending = stage === undefined || retry === undefined ? undefined : yield* ended(id);
                        return yield* ending?.by === 'action' ? track({ ...stages, id })(self) : Effect.fail(error);
                    }),
                ),
                Effect.onError((cause) => (Cause.hasFails(cause) ? Effect.void : close(id))),
            ),
        );
    };

const requests = (held: readonly Entry[], next: readonly Entry[], text: ReturnType<typeof texts>) => {
    const shown = new Set(next.map(({ key }) => key));
    const known = new Set(held.map(runOf));
    return [
        ...held.filter(({ key }) => !shown.has(key)).map(({ key }) => ({ _tag: 'RequestedClose' as const, id: `${key}` })),
        ...next
            .filter((entry) => !known.has(runOf(entry)))
            .toReversed()
            .map((entry) => ({ _tag: 'RequestedAdd' as const, toast: { id: `${entry.key}`, title: `${wordOf(entry, text) ?? ''}${entry.label}`, description: entry.description, dismissible: entry.dismissible, timeout: 0, priority: entry.tone === 'danger' ? ('high' as const) : ('low' as const) } })),
    ];
};

const clock = (runs: readonly string[]) =>
    Effect.gen(function* () {
        const registry = yield* AtomRegistry.AtomRegistry;
        const started = yield* Clock.currentTimeNanos;
        const left = registry.get(entries.atom).flatMap((entry) => (runs.includes(runOf(entry)) ? [Duration.subtract(lifetime(entry), entry.spent)] : []));
        const advance = Effect.map(Clock.currentTimeNanos, (now) => registry.set(entries.atom, Change.Advanced({ runs, elapsed: Duration.nanos(now - started) })));
        yield* Array.match(left, { onEmpty: () => Effect.never, onNonEmpty: (waits) => Effect.sleep(Array.min(waits, Duration.Order)) }).pipe(Effect.ensuring(advance));
    }).pipe(Effect.forever, Stream.fromEffectDrain);

const Relay = Html.component({ name: 'ToastsRelay', props: Schema.Struct({ locale: Schema.optionalKey(Locale), runs: Schema.Array(Schema.String) }), model: Schema.Null, message: ToastProvider.receives }).make({
    init: () => null,
    update: ($, request) => $.send(ToastProvider, request),
    subscriptions: ({ props: { locale, runs } }) => {
        const text = texts(locale);
        return [
            Subscription.make('requests', [text.locale.baseName], () =>
                Atom.toStream(entries.atom).pipe(
                    Stream.mapAccum(
                        (): readonly Entry[] => [],
                        (held, all) => {
                            const next = all.filter(isOpen);
                            return [next, requests(held, next, text)];
                        },
                    ),
                ),
            ),
            runs.length > 0 && Subscription.make('clock', runs, () => clock(runs)),
        ];
    },
    view: () => View.text(''),
});

const Provider = decorate(ToastProvider);

const card =
    (h: Html.H<typeof Message.Type>, parts: Component.Headless.Parts<typeof ToastProvider>, { text, closes, swipe }: { readonly text: ReturnType<typeof texts>; readonly closes: string; readonly swipe: Parameters<typeof Drag>[0] }) =>
    (toast: (typeof parts)['toasts'][number], entry: Entry) => {
        const { key, posted, label, description, tone, leading, details, progress, actions = [], ending, dismissible = true } = entry;
        const end = (how: typeof Ending.Type) => Message.Ended({ key, ending: how });
        return parts
            .content({ element: h.div, toast })
            .onMount(Drag({ ...swipe, disabled: !dismissible || ending !== undefined }).pipe(Mount.map((event) => Message.Swiped({ key, event }))))
            .children(
                decorate(h.div.attr('part', 'Toasts-popup'), 'popup', { tone }).children(
                    h.span.attr('part', 'Toasts-grip'),
                    posted === 0 ? undefined : h.span.key(`again-${posted}`).attrs({ part: 'Toasts-again', 'data-phase': 'once' }),
                    h.div.attr('part', 'Toasts-row').children(
                        leading === undefined && progress !== null && !isNamed(tone)
                            ? undefined
                            : h.span
                                  .key(`sign-${posted}`)
                                  .attrs({ part: 'Toasts-sign', 'data-phase': progress === null ? '' : undefined, 'data-presence': posted > 0 && progress !== null ? 'added' : undefined, 'aria-hidden': 'true' })
                                  .style(Presence.style({ enter: { opacity: 0, scale: 0.8 } }))
                                  .children(progress === null ? undefined : leading?.(h)),
                        h.div.attr('part', 'Toasts-text').children(
                            parts.title({ element: h.p, toast }).children(
                                UndefinedOr.map(wordOf(entry, text), (word) => h.span.attr('data-visually-hidden', '').children(word)),
                                label,
                            ),
                            description === undefined ? undefined : parts.description({ element: h.p, toast }).children(description),
                        ),
                        actions.map((action, index) => Button(h, { element: parts.action({ element: decorate(h.button.key(`action-${index}`), 'button', { size: 's' }), toast }), onPress: end({ by: 'action', index }) }).children(action.label)),
                        dismissible ? Button(h, { element: decorate(h.button.attrs({ part: 'Toasts-close', 'aria-label': closes }), 'button', { size: 's', variant: 'ghost', shape: 'square' }), onPress: end({ by: 'close' }) }) : undefined,
                    ),
                    typeof progress === 'number'
                        ? Progress(h, {
                              key: 'progress',
                              props: { value: progress, max: 1 },
                              view: (bar) => bar.root(h.div.attr('data-progress', '')).children(bar.label(h.span.attr('data-visually-hidden', '')).children(label), bar.track(h.div.attr('data-progress-track', '')).children(bar.indicator(h.div.attr('data-progress-indicator', '')))),
                          })
                        : undefined,
                    details === undefined ? undefined : decorate(h.details.attr('part', 'Toasts-details'), 'disclosure').children(h.summary(text.details), h.p(details)),
                ),
            );
    };

const Host = Html.component({
    name: 'Toasts',
    props: Props,
    model: Schema.Struct({ swiping: Schema.NullOr(Schema.Int), focused: Schema.Boolean, visible: Schema.Boolean }),
    message: Message,
    reads: { entries, locale: { provider: LocaleProvider, optional: true }, direction: { provider: DirectionProvider, optional: true } },
}).make({
    init: () => ({ swiping: null, focused: true, visible: true }),
    update: {
        Focused: ($, { focused }) => $.evolve({ focused }),
        Shown: ($, { visible }) => $.evolve({ visible }),
        Ended: ($, { key, ending }) => $.run(entries.set(Change.Ended({ where: { key }, ending }))),
        Swiped: ($, { key, event }) =>
            Drag.Event.match(event, {
                Started: () => $.evolve({ swiping: key }),
                Released: ({ target: { x, y } }) => $.evolve({ swiping: null }).run(...(x === 0 && y === 0 ? [] : [entries.set(Change.Ended({ where: { key }, ending: { by: 'swipe', toward: { x: Math.sign(x), y: Math.sign(y) } } }))])),
                Settled: () => $.model,
                Cancelled: () => $.evolve({ swiping: null }),
            }),
    },
    subscriptions: () => [HtmlSubscription.onWindow('focus', Message.Focused({ focused: true })), HtmlSubscription.onWindow('blur', ({ within }) => Message.Focused({ focused: within === true })), HtmlSubscription.onVisibility((visible) => Message.Shown({ visible }))],
    view: (h, { swiping, focused, visible }) => {
        const { place: { block = 'end', inline = 'end' } = {}, limit = 3 } = h.props;
        const text = texts(h.reads.locale);
        const direction = h.reads.direction?.direction === 'rtl' ? -1 : 1;
        const outward = { true: { minimum: 0 }, false: { maximum: 0 } };
        const rest = Snap.cases.Detents.make({ at: [0], within: FINGER });
        const swipe = { axis: inline === 'center' ? ('y' as const) : ('dominant' as const), handle: `[part~='Toasts-grip']`, bounds: { _tag: 'Box' as const, x: outward[`${(inline === 'end') === (direction === 1)}`], y: outward[`${block === 'end'}`] }, snap: { x: rest, y: rest } };
        const posted = new Map(h.reads.entries.map((entry) => [`${entry.key}`, entry]));
        const timed = h.reads.entries
            .filter(isOpen)
            .slice(0, limit)
            .filter((entry) => entry.ending === undefined && Duration.isFinite(lifetime(entry)));
        return Provider(h, {
            props: { timeout: 0, limit },
            onEmit: { Dismissed: ({ id }) => Message.Ended({ key: Number(id), ending: { by: 'escape' } }) },
            view: (parts) => {
                const reading = parts.expanded || swiping !== null;
                const draw = card(h, parts, { text, swipe, closes: LocaleProvider.text(h.reads.locale).close });
                return h.div
                    .attrs({ part: 'Toasts', 'data-block': block, 'data-inline': inline, 'data-expanded': reading ? '' : undefined })
                    .onMount(VirtualKeyboard.TrackKeyboard().pipe(Mount.map(() => Component.noop)))
                    .children(
                        Relay(h, { key: 'relay', props: { ...(h.reads.locale !== undefined && { locale: h.reads.locale }), runs: reading || !focused || !visible ? [] : timed.map(runOf) } }),
                        parts.viewport(h.div.attrs({ 'aria-label': text.toasts, 'aria-keyshortcuts': 'F6' })).children(
                            parts.toasts.map((toast) => {
                                const entry = posted.get(toast.id);
                                const element = entry?.ending?.by === 'swipe' ? h.div.style(Presence.style({ exit: { x: `${entry.ending.toward.x * direction * 100}%`, y: `${entry.ending.toward.y * 100}%` } })) : h.div;
                                return parts.root({ element, toast }).children(entry === undefined ? undefined : draw(toast, entry));
                            }),
                        ),
                    );
            },
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Toasts = Object.assign(<Msg>(h: Html.H<Msg>, options: typeof Props.Type) => Host(h, { props: options }), { entries, add, ask, track, close });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Toasts };
