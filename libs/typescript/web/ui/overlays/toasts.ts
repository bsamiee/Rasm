import { Locale } from '@rasm/intl/locale';
import { translate } from '@rasm/intl/translate';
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

const READING_TIME = { minimum: Duration.seconds(4), perCharacter: Duration.millis(60) };

const SWIPE_THRESHOLD = 44;

const HISTORY_LIMIT = 100;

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

interface ToastOptions extends Toast<unknown> {
    readonly retryable?: boolean | undefined;
}

type ToastContent = Omit<Toast, 'id' | 'actions'>;

const Dismissal = Schema.Union([Schema.Struct({ reason: Schema.Literal('action'), index: Schema.Int }), Schema.Struct({ reason: Schema.Literal('swipe'), direction: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }) }), Schema.Struct({ reason: Schema.Literals(['close', 'escape', 'timeout', 'programmatic']) })]);

interface Entry extends ToastOptions {
    readonly id: string;
    readonly key: number;
    readonly revision: number;
    readonly elapsed: Duration.Duration;
    readonly dismissal?: typeof Dismissal.Type | undefined;
}

type Change = Data.TaggedEnum<{
    Posted: { readonly toast: ToastOptions & { readonly id: string }; readonly existingOnly: boolean };
    Dismissed: { readonly target: Partial<Pick<Entry, 'id' | 'key'>>; readonly dismissal: typeof Dismissal.Type };
    Elapsed: { readonly timerIds: readonly string[]; readonly duration: Duration.Duration };
}>;

const Change = Data.taggedEnum<Change>();

const Props = Schema.Struct({ place: Schema.optionalKey(Schema.Struct({ block: Schema.optionalKey(Schema.Literals(['start', 'end'])), inline: Schema.optionalKey(Schema.Literals(['start', 'center', 'end'])) })), limit: Schema.optionalKey(Schema.Int) });

const Message = UiSchema.TaggedEnum({ Dismissed: { key: Schema.Int, dismissal: Dismissal }, Dragged: { key: Schema.Int, event: Drag.Event }, ChangedWindowFocus: { focused: Schema.Boolean }, ChangedVisibility: { visible: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate(
    'en',
    { toasts: 'Notifications', success: 'Success', warning: 'Warning', danger: 'Error', details: 'Details' },
    { ar: { toasts: 'الإشعارات', success: 'نجاح', warning: 'تحذير', danger: 'خطأ', details: 'التفاصيل' }, fa: { toasts: 'اعلان‌ها', success: 'موفق', warning: 'هشدار', danger: 'خطا', details: 'جزئیات' } },
);

const isSeverity = Schema.is(Schema.Literals(['success', 'warning', 'danger']));

const formatSeverity = ({ tone }: Toast<unknown>, text: ReturnType<typeof texts>) => (isSeverity(tone) ? `${text[tone]}: ` : undefined);

const isOpen = ({ dismissal, retryable = false }: Entry) => dismissal === undefined || (retryable && dismissal.reason === 'action');

const toTimerId = ({ key, revision }: Entry) => `${key}.${revision}`;

const resolveDuration = ({ label, description = '', tone, details, progress, actions = [], duration }: Entry) => {
    const isPersistent = tone === 'warning' || tone === 'danger' || details !== undefined || progress !== undefined || actions.length > 0;
    return Duration.fromInputUnsafe(duration ?? (isPersistent ? Duration.infinity : Duration.max(READING_TIME.minimum, Duration.times(READING_TIME.perCharacter, label.length + description.length))));
};

const reduce = (toasts: readonly Entry[]) =>
    Change.$match({
        Posted: ({ toast, existingOnly }): readonly Entry[] => {
            const current = toasts.find((entry) => entry.id === toast.id && isOpen(entry));
            const expired = new Set(toasts.filter((entry) => !isOpen(entry)).slice(HISTORY_LIMIT));
            const isProgressUpdate = current?.progress !== undefined && toast.progress !== undefined;
            const inserted = existingOnly ? [] : [{ ...toast, key: (toasts[0]?.key ?? 0) + 1, revision: 0, elapsed: Duration.zero }];
            return current === undefined ? [...inserted, ...toasts.filter((entry) => !expired.has(entry))] : toasts.map((entry) => (entry === current ? { ...toast, key: current.key, revision: current.revision + (isProgressUpdate ? 0 : 1), elapsed: Duration.zero } : entry));
        },
        Dismissed: ({ target, dismissal }) => toasts.map((entry) => (isOpen(entry) && Struct.keys(target).every((field) => entry[field] === target[field]) ? { ...entry, dismissal } : entry)),
        Elapsed: ({ timerIds, duration }) =>
            toasts.map((entry) => {
                const elapsed = Duration.sum(entry.elapsed, duration);
                return timerIds.includes(toTimerId(entry)) ? { ...entry, elapsed, ...(Duration.isGreaterThanOrEqualTo(elapsed, resolveDuration(entry)) && { dismissal: { reason: 'timeout' as const } }) } : entry;
            }),
    });

const entries: UiAtom.Writable<'Toasts', readonly Entry[], Change> = UiAtom.share(
    Atom.writable(
        (): readonly Entry[] => [],
        (context, change: Change) => context.setSelf(reduce(context.get(entries.atom))(change)),
    ).pipe(Atom.keepAlive),
    { name: 'Toasts' },
);

const post = (toast: ToastOptions, { existingOnly = false }: { readonly existingOnly?: boolean | undefined } = {}) =>
    AtomRegistry.AtomRegistry.useSync((registry) =>
        registry.modify(entries.atom, (toasts) => {
            const id = toast.id ?? `toast-${(toasts[0]?.key ?? 0) + 1}`;
            return [id, Change.Posted({ toast: { ...toast, id }, existingOnly })];
        }),
    );

const add = (toast: Toast) => post(toast);

const close = (id?: string) => AtomRegistry.AtomRegistry.useSync((registry) => registry.set(entries.atom, Change.Dismissed({ target: id === undefined ? {} : { id }, dismissal: { reason: 'programmatic' } })));

const awaitDismissal = (id: string) =>
    Atom.toStream(entries.atom).pipe(
        Stream.map((toasts) => toasts.find((entry) => entry.id === id)?.dismissal),
        Stream.filter(Predicate.isNotUndefined),
        Stream.runHead,
        Effect.flatMap(Effect.fromOption),
        Effect.orDie,
    );

const ask = Effect.fnUntraced(function* <A>(toast: Toast<A>) {
    const id = yield* Effect.acquireRelease(post(toast), close);
    const dismissal = yield* awaitDismissal(id);
    return dismissal.reason === 'action' ? { reason: dismissal.reason, value: Option.getOrThrow(Array.get(toast.actions ?? [], dismissal.index)).value } : dismissal;
}, Effect.scoped);

const track =
    <A, E>(options: {
        readonly id?: string | undefined;
        readonly running: ToastContent;
        readonly progress?: Stream.Stream<number> | undefined;
        readonly success: (value: A) => ToastContent | undefined;
        readonly failure: (error: E) => ToastContent | undefined;
        readonly cancelLabel?: string | undefined;
        readonly retryLabel?: string | undefined;
    }) =>
    <R>(self: Effect.Effect<A, E, R>): Effect.Effect<A, E, R | AtomRegistry.AtomRegistry> => {
        const { running, progress = Stream.empty, success, failure, cancelLabel, retryLabel } = options;
        const createActions = (label: string | undefined) => (label === undefined ? [] : [{ label, value: undefined }]);
        const toast = { progress: null, ...running, id: options.id, actions: createActions(cancelLabel) };
        return Effect.flatMap(post(toast), (id) =>
            self.pipe(
                Effect.raceFirst(Effect.flatMap(awaitDismissal(id), ({ reason }) => (reason === 'action' ? Effect.interrupt : Effect.never))),
                Effect.raceFirst(
                    Effect.andThen(
                        Stream.runForEach(progress, (value) => post({ ...toast, id, progress: value }, { existingOnly: true })),
                        Effect.never,
                    ),
                ),
                Effect.tap((value) => UndefinedOr.match(success(value), { onUndefined: () => close(id), onDefined: (content) => Effect.asVoid(post({ tone: 'success', ...content, id }, { existingOnly: true })) })),
                Effect.catch(
                    Effect.fnUntraced(function* (error: E) {
                        const content = failure(error);
                        yield* content === undefined ? close(id) : post({ tone: 'danger', ...content, id, actions: createActions(retryLabel), retryable: true });
                        const dismissal = content === undefined || retryLabel === undefined ? undefined : yield* awaitDismissal(id);
                        return yield* dismissal?.reason === 'action' ? track({ ...options, id })(self) : Effect.fail(error);
                    }),
                ),
                Effect.onError((cause) => (Cause.hasFails(cause) ? Effect.void : close(id))),
            ),
        );
    };

const diffRequests = (previous: readonly Entry[], current: readonly Entry[], text: ReturnType<typeof texts>) => {
    const currentKeys = new Set(current.map(({ key }) => key));
    const previousTimerIds = new Set(previous.map(toTimerId));
    return [
        ...previous.filter(({ key }) => !currentKeys.has(key)).map(({ key }) => ({ _tag: 'RequestedClose' as const, id: `${key}` })),
        ...current
            .filter((entry) => !previousTimerIds.has(toTimerId(entry)))
            .toReversed()
            .map((entry) => ({ _tag: 'RequestedAdd' as const, toast: { id: `${entry.key}`, title: `${formatSeverity(entry, text) ?? ''}${entry.label}`, description: entry.description, dismissible: entry.dismissible, timeout: 0, priority: entry.tone === 'danger' ? ('high' as const) : ('low' as const) } })),
    ];
};

const runTimers = (timerIds: readonly string[]) =>
    Effect.gen(function* () {
        const registry = yield* AtomRegistry.AtomRegistry;
        const startTime = yield* Clock.currentTimeNanos;
        const remaining = registry.get(entries.atom).flatMap((entry) => (timerIds.includes(toTimerId(entry)) ? [Duration.subtract(resolveDuration(entry), entry.elapsed)] : []));
        const recordElapsed = Effect.map(Clock.currentTimeNanos, (now) => registry.set(entries.atom, Change.Elapsed({ timerIds, duration: Duration.nanos(now - startTime) })));
        yield* Array.match(remaining, { onEmpty: () => Effect.never, onNonEmpty: (durations) => Effect.sleep(Array.min(durations, Duration.Order)) }).pipe(Effect.ensuring(recordElapsed));
    }).pipe(Effect.forever, Stream.fromEffectDrain);

const Relay = Html.component({ name: 'ToastsRelay', props: Schema.Struct({ locale: Schema.optionalKey(Locale), timerIds: Schema.Array(Schema.String) }), model: Schema.Null, message: ToastProvider.receives }).make({
    init: () => null,
    update: ($, request) => $.send(ToastProvider, request),
    subscriptions: ({ props: { locale, timerIds } }) => {
        const text = texts(locale);
        return [
            Subscription.make('requests', [text.locale.baseName], () =>
                Atom.toStream(entries.atom).pipe(
                    Stream.mapAccum(
                        (): readonly Entry[] => [],
                        (previous, toasts) => {
                            const current = toasts.filter(isOpen);
                            return [current, diffRequests(previous, current, text)];
                        },
                    ),
                ),
            ),
            timerIds.length > 0 && Subscription.make('timers', timerIds, () => runTimers(timerIds)),
        ];
    },
    view: () => View.text(''),
});

const Provider = decorate(ToastProvider);

const renderCard =
    (h: Html.H<typeof Message.Type>, parts: Component.Headless.Parts<typeof ToastProvider>, { text, closeLabel, drag }: { readonly text: ReturnType<typeof texts>; readonly closeLabel: string; readonly drag: Parameters<typeof Drag>[0] }) =>
    (toast: (typeof parts)['toasts'][number], entry: Entry) => {
        const { key, revision, label, description, tone, leading, details, progress, actions = [], dismissal, dismissible = true } = entry;
        const dismiss = (by: typeof Dismissal.Type) => Message.Dismissed({ key, dismissal: by });
        return parts
            .content({ element: h.div, toast })
            .onMount(Drag({ ...drag, disabled: !dismissible || dismissal !== undefined }).pipe(Mount.map((event) => Message.Dragged({ key, event }))))
            .children(
                decorate(h.div.attr('part', 'Toasts-popup'), 'popup', { tone }).children(
                    h.span.attr('part', 'Toasts-swipe-area'),
                    revision === 0 ? undefined : h.span.key(`highlight-${revision}`).attrs({ part: 'Toasts-highlight', 'data-phase': 'once' }),
                    h.div.attr('part', 'Toasts-content').children(
                        leading === undefined && progress !== null && !isSeverity(tone)
                            ? undefined
                            : h.span
                                  .key(`icon-${revision}`)
                                  .attrs({ part: 'Toasts-icon', 'data-phase': progress === null ? '' : undefined, 'data-presence': revision > 0 && progress !== null ? 'added' : undefined, 'aria-hidden': 'true' })
                                  .style(Presence.style({ enter: { opacity: 0, scale: 0.8 } }))
                                  .children(progress === null ? undefined : leading?.(h)),
                        h.div.attr('part', 'Toasts-text').children(
                            parts.title({ element: h.p, toast }).children(
                                UndefinedOr.map(formatSeverity(entry, text), (severity) => h.span.attr('data-visually-hidden', '').children(severity)),
                                label,
                            ),
                            description === undefined ? undefined : parts.description({ element: h.p, toast }).children(description),
                        ),
                        actions.map((action, index) => Button(h, { element: parts.action({ element: decorate(h.button.key(`action-${index}`), 'button', { size: 's' }), toast }), onPress: dismiss({ reason: 'action', index }) }).children(action.label)),
                        dismissible ? Button(h, { element: decorate(h.button.attrs({ part: 'Toasts-close', 'aria-label': closeLabel }), 'button', { size: 's', variant: 'ghost', shape: 'square' }), onPress: dismiss({ reason: 'close' }) }) : undefined,
                    ),
                    typeof progress === 'number'
                        ? Progress(h, {
                              key: 'progress',
                              props: { value: progress, max: 1 },
                              view: ({ root, label: title, track: groove, indicator }) => root(h.div.attr('data-progress', '')).children(title(h.span.attr('data-visually-hidden', '')).children(label), groove(h.div.attr('data-progress-track', '')).children(indicator(h.div.attr('data-progress-indicator', '')))),
                          })
                        : undefined,
                    details === undefined ? undefined : decorate(h.details.attr('part', 'Toasts-details'), 'disclosure').children(h.summary(text.details), h.p(details)),
                ),
            );
    };

const Host = Html.component({
    name: 'Toasts',
    props: Props,
    model: Schema.Struct({ draggedKey: Schema.NullOr(Schema.Int), isWindowFocused: Schema.Boolean, isPageVisible: Schema.Boolean }),
    message: Message,
    reads: { entries, locale: { provider: LocaleProvider, optional: true }, direction: { provider: DirectionProvider, optional: true } },
}).make({
    init: () => ({ draggedKey: null, isWindowFocused: true, isPageVisible: true }),
    update: {
        ChangedWindowFocus: ($, { focused }) => $.evolve({ isWindowFocused: focused }),
        ChangedVisibility: ($, { visible }) => $.evolve({ isPageVisible: visible }),
        Dismissed: ($, { key, dismissal }) => $.run(entries.set(Change.Dismissed({ target: { key }, dismissal }))),
        Dragged: ($, { key, event }) =>
            Drag.Event.match(event, {
                Started: () => $.evolve({ draggedKey: key }),
                Released: ({ target: { x, y } }) => $.evolve({ draggedKey: null }).run(...(x === 0 && y === 0 ? [] : [entries.set(Change.Dismissed({ target: { key }, dismissal: { reason: 'swipe', direction: { x: Math.sign(x), y: Math.sign(y) } } }))])),
                Settled: () => $.model,
                Cancelled: () => $.evolve({ draggedKey: null }),
            }),
    },
    subscriptions: () => [HtmlSubscription.onWindow('focus', Message.ChangedWindowFocus({ focused: true })), HtmlSubscription.onWindow('blur', ({ within }) => Message.ChangedWindowFocus({ focused: within === true })), HtmlSubscription.onVisibility((visible) => Message.ChangedVisibility({ visible }))],
    view: (h, { draggedKey, isWindowFocused, isPageVisible }) => {
        const { place: { block = 'end', inline = 'end' } = {}, limit = 3 } = h.props;
        const text = texts(h.reads.locale);
        const inlineDirection = h.reads.direction?.direction === 'rtl' ? -1 : 1;
        const limits = { positive: { minimum: 0 }, negative: { maximum: 0 } };
        const origin = Snap.cases.Detents.make({ at: [0], tolerance: SWIPE_THRESHOLD });
        const drag = {
            axis: inline === 'center' ? ('y' as const) : ('dominant' as const),
            handle: `[part~='Toasts-swipe-area']`,
            bounds: { _tag: 'Box' as const, x: (inline === 'end') === (inlineDirection === 1) ? limits.positive : limits.negative, y: block === 'end' ? limits.positive : limits.negative },
            snap: { x: origin, y: origin },
        };
        const entriesByKey = new Map(h.reads.entries.map((entry) => [`${entry.key}`, entry]));
        const timedEntries = h.reads.entries
            .filter(isOpen)
            .slice(0, limit)
            .filter((entry) => entry.dismissal === undefined && Duration.isFinite(resolveDuration(entry)));
        return Provider(h, {
            props: { timeout: 0, limit },
            onEmit: { Dismissed: ({ id }) => Message.Dismissed({ key: Number(id), dismissal: { reason: 'escape' } }) },
            view: (parts) => {
                const isExpanded = parts.expanded || draggedKey !== null;
                const isPaused = isExpanded || !isWindowFocused || !isPageVisible;
                const renderToast = renderCard(h, parts, { text, drag, closeLabel: LocaleProvider.text(h.reads.locale).close });
                return h.div
                    .attrs({ part: 'Toasts', 'data-block': block, 'data-inline': inline, 'data-expanded': isExpanded ? '' : undefined })
                    .onMount(VirtualKeyboard.TrackKeyboard().pipe(Mount.map(() => Component.noop)))
                    .children(
                        Relay(h, { key: 'relay', props: { ...(h.reads.locale !== undefined && { locale: h.reads.locale }), timerIds: isPaused ? [] : timedEntries.map(toTimerId) } }),
                        parts.viewport(h.div.attrs({ 'aria-label': text.toasts, 'aria-keyshortcuts': 'F6' })).children(
                            parts.toasts.map((toast) => {
                                const entry = entriesByKey.get(toast.id);
                                const element = entry?.dismissal?.reason === 'swipe' ? h.div.style(Presence.style({ exit: { x: `${entry.dismissal.direction.x * inlineDirection * 100}%`, y: `${entry.dismissal.direction.y * 100}%` } })) : h.div;
                                return parts.root({ element, toast }).children(entry === undefined ? undefined : renderToast(toast, entry));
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
