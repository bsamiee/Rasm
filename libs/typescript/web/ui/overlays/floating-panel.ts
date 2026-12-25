import { Locale } from '@rasm/intl/locale';
import { translate } from '@rasm/intl/translate';
import { Drag } from '@rasm/web-motion/gestures/drag';
import { Effect, Function, Number, Option, Predicate, Queue, Record, Schema, Stream, Struct } from 'effect';
import { Command, Component, Mount, Renderer, UiSchema, type View } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { Dialog, DialogProps } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import { UiError } from '#/errors';
import { LocaleProvider, type Localized } from '#/localization';
import { OverlayTooltip } from '#/overlays/tooltip';
import { popup } from '#/popup';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { move: 'Move with the arrow keys', collapse: 'Collapse', detach: 'Open in its own window', detached: 'Shown in its own window' },
    { ar: { move: 'حرّك بمفاتيح الأسهم', collapse: 'طيّ', detach: 'فتح في نافذة مستقلة', detached: 'معروضة في نافذتها المستقلة' }, fa: { move: 'جابه‌جایی با کلیدهای جهت‌دار', collapse: 'جمع کردن', detach: 'باز کردن در پنجرهٔ جدا', detached: 'در پنجرهٔ جداگانه نشان داده می‌شود' } },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Position = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const directions: Record.ReadonlyRecord<string, (typeof Position)['Type']> = { ArrowUp: { x: 0, y: -1 }, ArrowDown: { x: 0, y: 1 }, ArrowLeft: { x: -1, y: 0 }, ArrowRight: { x: 1, y: 0 } };

const Message = UiSchema.TaggedEnum({ Moved: { place: Position }, PressedArrow: { direction: Position, isLargeStep: Schema.Boolean }, ToggledContent: {}, ToggledWindow: {}, RequestedOpen: { open: Schema.Boolean } });

const Events = UiSchema.TaggedEnum({ Moved: { place: Position }, RequestedOpen: { open: Schema.Boolean } });

const WindowProps = Schema.Struct({ view: Schema.declare((view): view is () => View.Input<unknown> => Predicate.isFunction(view)), locale: Schema.optional(Locale), title: Schema.String });

const WindowArgs = Schema.Struct({ ...WindowProps.fields, view: Schema.Any });

interface Options<Msg, R> extends StyleOptions {
    readonly key?: string | undefined;
    readonly title: string;
    readonly trigger?: Html.Element<Msg, R, Html.EventsOf<'button'>, HTMLButtonElement, 'button'> | undefined;
    readonly open?: boolean | undefined;
    readonly onOpen?: ((open: boolean) => Msg) | undefined;
    readonly summary?: View.Input<Msg, R>;
    readonly placement?: `${'top' | 'bottom'}-${'start' | 'center' | 'end'}` | 'start' | 'center' | 'end' | undefined;
    readonly place?: (typeof Position)['Type'] | undefined;
    readonly onPlace?: ((place: (typeof Position)['Type']) => Msg) | undefined;
    readonly detachable?: boolean | undefined;
    readonly children: () => View.Input<Msg, R>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const HeaderRef = Html.ref('PanelHeader', 'div');

const StatefulDialog = popup(Dialog, DialogProps.mapFields(Struct.assign(popup.fields)));

const Move = Command.make('PanelMove', { args: { place: Position, direction: Position, isLargeStep: Schema.Boolean } }, ({ place, direction, isLargeStep }) =>
    Renderer.Refs.use((refs) => refs.lookup(HeaderRef)).pipe(
        Effect.map((element) => {
            const closest = (part: string) => Option.flatMapNullishOr(element, (header) => header.closest<HTMLElement>(`[part~='${part}']`));
            return Option.match(Option.all({ header: element, panel: closest('Panel-frame'), viewport: closest('Panel-viewport') }), {
                onNone: () => Message.Moved({ place }),
                onSome: ({ header, panel, viewport }) => {
                    const step = isLargeStep ? { x: panel.offsetWidth, y: panel.offsetHeight } : { x: header.offsetHeight, y: header.offsetHeight };
                    return Message.Moved({
                        place: {
                            x: Number.clamp(place.x + direction.x * step.x, { minimum: -panel.offsetLeft, maximum: viewport.clientWidth - panel.offsetWidth - panel.offsetLeft }),
                            y: Number.clamp(place.y + direction.y * step.y, { minimum: -panel.offsetTop, maximum: viewport.clientHeight - panel.offsetHeight - panel.offsetTop }),
                        },
                    });
                },
            });
        }),
    ),
);

const openWindow = (opener: Window, size: { readonly width: number; readonly height: number }) =>
    Effect.tryPromise({ try: () => opener.documentPictureInPicture.requestWindow(size), catch: UiError.from({ _tag: 'Refused' }, 'documentPictureInPicture') }).pipe(
        Effect.catch(() =>
            Effect.flatMap(
                Effect.sync(() => opener.open('', '', `popup,width=${size.width},height=${size.height}`)),
                Effect.fromNullishOr,
            ),
        ),
    );

const copyStyles = (source: Document, target: Document): MutationObserver => {
    const copyAttributes = () => [...source.documentElement.attributes].forEach(({ name, value }) => target.documentElement.setAttribute(name, value));
    const copySheets = () => {
        const elements = [...source.head.querySelectorAll('style, link[rel~="stylesheet"]')].map((element) => target.importNode(element, true));
        const adoptedSheets = source.adoptedStyleSheets.map((sheet) => Object.assign(target.createElement('style'), { textContent: [...sheet.cssRules].map(({ cssText }) => cssText).join('\n') }));
        target.head.replaceChildren(...elements, ...adoptedSheets);
    };
    const observer = new MutationObserver((records) => {
        copyAttributes();
        (records.some(({ type }) => type === 'childList') ? copySheets : Function.constVoid)();
    });
    copyAttributes();
    copySheets();
    observer.observe(source.documentElement, { attributes: true });
    observer.observe(source.head, { childList: true });
    return observer;
};

const PanelWindow = Html.component({ name: 'PanelWindow', props: WindowProps, model: Schema.Null, message: Schema.Unknown, events: Schema.Unknown }).make({
    init: () => null,
    update: ($, message) => $.emit(message),
    view: (h) => {
        const { view, locale = new Intl.Locale('en'), title } = h.props;
        return LocaleProvider(h, { props: { locale }, view: (region) => h.main.attrs({ ...region, part: 'Panel-window', 'aria-label': title }).children(view(), OverlayTooltip(h, {})) });
    },
});

const ShowInWindow: <Msg, R>(props: Omit<(typeof WindowProps)['Type'], 'view'> & { readonly view: () => View.Input<Msg, R> }) => Mount.Issued<Msg, never, HTMLElement> = Mount.makeStream('PanelShowInWindow', { args: WindowArgs }, (node: HTMLElement, args, changes) =>
    Stream.callback<(typeof WindowArgs.fields.view)['Type']>(
        Effect.fnUntraced(
            function* (messages) {
                const page = node.ownerDocument;
                const signal = yield* Effect.abortSignal;
                const { width, height } = (node.closest("[part~='Panel-frame']") ?? node).getBoundingClientRect();
                const panelWindow = yield* Effect.acquireRelease(openWindow(page.defaultView ?? globalThis.window, { width: Math.ceil(width), height: Math.ceil(height) }), (opened) => Effect.sync(() => opened.close()));
                yield* Effect.acquireRelease(
                    Effect.sync(() => copyStyles(page, panelWindow.document)),
                    (observer) => Effect.sync(() => observer.disconnect()),
                );
                Object.assign(panelWindow.document, { title: args.title });
                panelWindow.addEventListener('pagehide', () => node.click(), { once: true, signal });
                page.defaultView?.addEventListener('pagehide', () => panelWindow.close(), { once: true, signal });
                const root = yield* BrowserHost.mountEffect(PanelWindow, args, panelWindow.document.body, {
                    head: false,
                    key: node.id,
                    onEmit: (message) => {
                        Queue.offerUnsafe(messages, message);
                    },
                });
                yield* Stream.runForEach(changes, (props) => Effect.sync(() => root.setProps(props)));
            },
            Effect.catch(() => Effect.sync(() => node.click())),
        ),
    ),
);

const Panel = Html.component({ name: 'Panel', props: Schema.Struct({ open: Schema.optional(Schema.Boolean), place: Schema.optional(Position) }), model: Schema.Struct({ place: Position, isCollapsed: Schema.Boolean, isDetached: Schema.Boolean }), message: Message, events: Events, restore: false }).make({
    init: ({ props }) => ({ place: props.place ?? { x: 0, y: 0 }, isCollapsed: false, isDetached: false }),
    onPropsChange: ({ place }, previous) => (place === undefined || (place.x === previous.place?.x && place.y === previous.place.y) ? undefined : Message.Moved({ place })),
    update: {
        Moved: ($, { place }) => (place.x === $.model.place.x && place.y === $.model.place.y ? $.model : $.evolve({ place: () => place }).emit(Events.Moved({ place }))),
        PressedArrow: ($, { direction, isLargeStep }) => $.run(Move.make({ place: $.model.place, direction, isLargeStep })),
        ToggledContent: ($) => $.evolve({ isCollapsed: !$.model.isCollapsed }),
        ToggledWindow: ($) => $.evolve({ isDetached: !$.model.isDetached }),
        RequestedOpen: ($, { open }) => $.evolve({ isDetached: open && $.model.isDetached }).emit(Events.RequestedOpen({ open })),
    },
    parts: (p, { place, isCollapsed, isDetached }) =>
        p.child(StatefulDialog, {
            props: { ...Struct.pick(p.props, ['open']), modal: false, topLayer: false, disablePointerDismissal: true },
            onEmit: { RequestedOpen: () => Message.RequestedOpen({ open: true }), RequestedClose: () => Message.RequestedOpen({ open: false }), Settled: () => undefined },
            parts: (dialog) => ({
                ...dialog,
                isCollapsed,
                isDetached,
                frame: p.part('div', (b) =>
                    b
                        .style({ '--drag-x': `${place.x}px`, '--drag-y': `${place.y}px` })
                        .onMount(Drag({ handle: "[part~='Panel-header']", offset: place, bounds: { _tag: 'Within', selector: "[part~='Panel-viewport']" } }).pipe(Mount.map((event) => (event._tag === 'Released' ? Message.Moved({ place: event.target }) : Component.noop)))),
                ),
                header: p.part('div', (b) => b.ref(HeaderRef)),
                move: p.part('button', (b) => b.attr('type', 'button').on('keydown', ({ key, shift }) => Option.getOrUndefined(Option.map(Record.get(directions, key), (direction) => Message.PressedArrow({ direction, isLargeStep: shift }))), { preventDefault: true })),
                collapse: p.part('button', (b) => b.attrs({ type: 'button', 'aria-expanded': `${!isCollapsed}` }).on('click', Message.ToggledContent())),
                detach: p.part('button', (b) => b.attrs({ type: 'button', 'aria-pressed': `${isDetached}` }).on('click', Message.ToggledWindow())),
            }),
        }),
});

const DecoratedPanel = decorate(Panel);

const FloatingPanel = <Msg, R = never>(h: Localized<Msg>, options: Options<Msg, R>) => {
    const { key, title, trigger, onOpen, summary, placement = 'center', onPlace, detachable = false, children } = options;
    const text = texts(h.reads.locale);
    const drawButton = (label: string) => decorate(h.button.attr('aria-label', label), 'button', { size: 'xs', variant: 'ghost', shape: 'square' });
    return DecoratedPanel(h, {
        ...(key !== undefined && { key }),
        props: Struct.pick(options, ['open', 'place']),
        onEmit: { Moved: ({ place }) => onPlace?.(place), RequestedOpen: ({ open }) => onOpen?.(open) },
        view: (panel) => {
            const detachButton = panel.detach(drawButton(text.detach));
            const windowButton = panel.isDetached ? detachButton.onMount(ShowInWindow({ view: children, locale: h.reads.locale, title })) : detachButton;
            const drawContent = panel.isCollapsed ? () => summary : children;
            return h.span
                .style({ display: 'contents' })
                .children(
                    trigger === undefined ? undefined : panel.trigger(trigger),
                    panel
                        .portal(h.div)
                        ?.children(
                            panel
                                .viewport(h.div.attr('data-placement', placement))
                                .children(
                                    panel
                                        .frame(h.div)
                                        .children(
                                            panel
                                                .popup(decorate(h.div, 'popup', Struct.pick(options, ['size', 'tone', 'variant', 'density', 'scheme'])))
                                                .children(
                                                    panel
                                                        .header(h.div)
                                                        .children(
                                                            panel.title(h.h2).children(title),
                                                            panel.move(drawButton(text.move)),
                                                            summary === undefined ? undefined : panel.collapse(drawButton(text.collapse)),
                                                            detachable ? windowButton : undefined,
                                                            panel.close(drawButton(LocaleProvider.text(h.reads.locale).close)),
                                                        ),
                                                    h.div.attr('part', 'Panel-content').children(panel.isDetached ? h.p.children(text.detached) : drawContent()),
                                                ),
                                        ),
                                ),
                        ),
                );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { FloatingPanel };
