import { translate } from '@rasm/intl/translate';
import { isForeground } from '@rasm/web-interaction/focus/is-foreground';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { scrollContainers } from '@rasm/web-interaction/scroll/containers';
import { Array, Duration, Effect, MutableRef, Option, Queue, Record, Schema, Stream } from 'effect';
import { Component, Mount, Router, UiSchema, View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Progress, VirtualKeyboard } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { Icon } from '#/display/icon';
import { Resize } from '#/interaction/resize';
import type { Localized } from '#/localization';
import { Preference } from '#/preference';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { skip: 'Skip to content', skipTo: ({ label }: { readonly label: string }) => `Skip to ${label}`, loading: 'Loading page' },
    { ar: { skip: 'تخطَّ إلى المحتوى', skipTo: ({ label }) => `تخطَّ إلى ${label}`, loading: 'جارٍ تحميل الصفحة' }, fa: { skip: 'رفتن به محتوا', skipTo: ({ label }) => `رفتن به ${label}`, loading: 'در حال بارگیری صفحه' } },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Form = Schema.Literals(['expanded', 'rail', 'hidden']);

const Sidebar = Schema.Struct({ forms: Schema.NonEmptyArray(Form), width: Schema.String });

const Props = Schema.Struct({ current: Schema.optional(Schema.String), path: Schema.Literals(['address', 'own']), loadingDelay: Schema.Duration, minimum: Schema.String, sidebars: Schema.Record(Schema.String, Sidebar) });

const Message = UiSchema.TaggedEnum({ ToggledOverlay: { name: Schema.String, open: Schema.Boolean }, ChangedForm: { name: Schema.String }, ChangedCurrent: {}, ChangedLoading: { loading: Schema.Boolean } });

interface SidebarOptions<Msg, R> extends Partial<typeof Sidebar.Type> {
    readonly label: string;
    readonly side?: 'start' | 'end';
    readonly narrow?: 'drawer' | 'bar';
    readonly children: View.Input<Msg, R>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const landmarksOf = (node: Element) => [...node.querySelectorAll<HTMLElement>('[data-landmark]')].filter((landmark) => landmark.closest('[data-app-shell]') === node && landmark.checkVisibility());

const scrollerOf = (node: Element) => scrollContainers(node).find(({ free, element }) => free.y || element === node.ownerDocument.scrollingElement)?.element;

const followLayout = (node: HTMLElement) =>
    Stream.callback<never>(() =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const padded = MutableRef.make<HTMLElement | undefined>(undefined);
                const pad = (scroller: HTMLElement | undefined, height: number) => {
                    MutableRef.getAndSet(padded, scroller)?.style.removeProperty('scroll-padding-block-start');
                    scroller?.style.setProperty('scroll-padding-block-start', `${height}px`);
                };
                const apply = () => {
                    const bar = node.querySelector(':scope > [data-pinned]') ?? node.querySelector(':scope > header');
                    const height = bar?.getBoundingClientRect().height ?? 0;
                    const scroller = scrollerOf(node);
                    node.style.setProperty('--app-shell-bar', `${height}px`);
                    pad(scroller instanceof HTMLElement ? scroller : undefined, height);
                    landmarksOf(node)
                        .filter((landmark) => landmark.matches(':popover-open') && getComputedStyle(landmark).getPropertyValue('--sidebar-fits') === '1')
                        .forEach((landmark) => {
                            landmark.hidePopover();
                        });
                };
                const sizes = new ResizeObserver(apply);
                const observe = () => {
                    sizes.disconnect();
                    [node, ...node.children].forEach((element) => {
                        sizes.observe(element, { box: 'border-box' });
                    });
                };
                const parts = new MutationObserver(observe);
                parts.observe(node, { childList: true });
                observe();
                return () => {
                    parts.disconnect();
                    sizes.disconnect();
                    pad(undefined, 0);
                };
            }),
            Effect.sync,
        ),
    );

const followKeyboard = (node: HTMLElement) =>
    VirtualKeyboard.watch(node).pipe(
        Stream.tap((band) =>
            Effect.sync(() => {
                node.style.setProperty('--keyboard-inset', `${band?.inset ?? 0}px`);
            }),
        ),
        Stream.drain,
    );

const followScroll = (node: HTMLElement) => {
    const start = scrollerOf(node)?.scrollTop ?? 0;
    const last = MutableRef.make({ top: start, turn: start, isDown: false });
    return Stream.fromEventListener<Event>(node.ownerDocument, 'scroll', { capture: true, passive: true }).pipe(
        Stream.map(({ target }) => (target instanceof Document ? target.scrollingElement : target)),
        Stream.filter((scroller) => scroller instanceof Element && scroller.contains(node)),
        Stream.tap((scroller) =>
            Effect.sync(() => {
                const top = scroller instanceof Element ? Math.max(0, scroller.scrollTop) : 0;
                const { turn, isDown } = MutableRef.updateAndGet(last, (previous) => {
                    const isDescending = top === previous.top ? previous.isDown : top > previous.top;
                    return { top, isDown: isDescending, turn: isDescending === previous.isDown ? previous.turn : previous.top };
                });
                landmarksOf(node).forEach((landmark) => {
                    landmark.toggleAttribute('data-away', isDown && (Object.hasOwn(landmark.dataset, 'away') || top - turn > landmark.offsetHeight));
                });
            }),
        ),
        Stream.drain,
    );
};

const followFocus = (node: HTMLElement) => {
    const lastFocused = new Map<HTMLElement, HTMLElement>();
    const landmarkOf = (element: Element | null) => landmarksOf(node).find((landmark) => landmark.contains(element));
    const move = (offset: 1 | -1) => {
        const landmarks = landmarksOf(node);
        const current = landmarks.findIndex((landmark) => landmark.contains(node.ownerDocument.activeElement));
        const start = current === -1 && offset === -1 ? 0 : current;
        const next = landmarks[(start + offset + landmarks.length) % landmarks.length];
        const previous = next === undefined ? undefined : lastFocused.get(next);
        (previous?.checkVisibility() === true && next?.contains(previous) === true ? previous : next)?.focus();
    };
    return Stream.merge(
        Stream.fromEventListener<FocusEvent>(node, 'focusin').pipe(
            Stream.tap(({ target }) =>
                Effect.sync(() => {
                    const landmark = target instanceof HTMLElement ? landmarkOf(target) : undefined;
                    (landmark !== undefined && target instanceof HTMLElement ? [[landmark, target] as const] : []).forEach(([region, element]) => {
                        lastFocused.set(region, element);
                    });
                }),
            ),
        ),
        Stream.tap(Shortcuts.stream({ next: { hotkey: 'F6' }, previous: { hotkey: 'Shift+F6' } }, { accepts: () => isForeground(node) }), ({ id }) => Effect.sync(() => move(id === 'next' ? 1 : -1))),
    ).pipe(Stream.drain);
};

const followPresses = (node: HTMLElement, path: (typeof Props.Type)['path']) =>
    Effect.serviceOption(Router.Router).pipe(
        Effect.map((router) =>
            Stream.callback<string>((queue) =>
                Effect.gen(function* () {
                    const signal = yield* Effect.abortSignal;
                    const press = (event: MouseEvent) => {
                        const { target, button, metaKey, ctrlKey, shiftKey, altKey, defaultPrevented } = event;
                        const isPlain = button === 0 && !(metaKey || ctrlKey || shiftKey || altKey || defaultPrevented);
                        const link = isPlain && target instanceof Element ? target.closest('a') : null;
                        const isRouted = path === 'own' && Option.isSome(router) && link?.origin === location.origin && !link.hasAttribute('download') && !link.relList.contains('external') && ['', '_self'].includes(link.target);
                        const href = link?.getAttribute('href') ?? '';
                        const region = href.startsWith('#') && (isRouted || link?.matches('[data-skip-link]') === true) ? node.ownerDocument.getElementById(href.slice(1)) : null;
                        (isRouted || region !== null ? event : undefined)?.preventDefault();
                        region?.scrollIntoView({ block: 'start' });
                        region?.focus({ preventScroll: true });
                        Queue.offerAllUnsafe(queue, isRouted && region === null ? [href] : []);
                    };
                    node.addEventListener('click', press, { signal });
                }),
            ).pipe(Stream.mapEffect((href) => Option.match(router, { onNone: () => Effect.void, onSome: ({ navigate }) => navigate(href) }))),
        ),
        Stream.unwrap,
        Stream.drain,
    );

const followLoading = (delay: Duration.Duration) =>
    Effect.serviceOption(Router.Router).pipe(
        Effect.map(
            Option.match({
                onNone: () => Stream.empty,
                onSome: ({ changes, settled }) =>
                    Stream.zipLatestWith(changes, settled, ({ seq }, { location: { seq: settledSeq } }) => seq > settledSeq).pipe(
                        Stream.changes,
                        Stream.switchMap((loading) => (loading ? Stream.fromEffect(Effect.as(Effect.sleep(delay), loading)) : Stream.succeed(loading))),
                        Stream.map((loading) => Message.ChangedLoading({ loading })),
                    ),
            }),
        ),
        Stream.unwrap,
    );

const Follow = Mount.makeStream('AppShellFollow', { args: { path: Props.fields.path, loadingDelay: Props.fields.loadingDelay } }, (node: HTMLElement, { path, loadingDelay }) =>
    Stream.mergeAll([followLayout(node), followKeyboard(node), followScroll(node), followFocus(node), followPresses(node, path), followLoading(loadingDelay)], { concurrency: 'unbounded' }),
);

const sticky = Mount.make('AppShellSticky', { args: { selector: Schema.optionalKey(Schema.String), property: Schema.optionalKey(Schema.String), target: Schema.optionalKey(Schema.Literals(['parent', 'document'])) } }, (node: HTMLElement, { selector, property = '--app-shell-sticky', target = 'document' }) => {
    const observed = selector === undefined ? Option.some(node) : Option.fromNullOr(node.querySelector<HTMLElement>(selector));
    const host = target === 'parent' ? node.parentElement : node.ownerDocument.documentElement;
    return Option.match(observed, {
        onNone: () => Effect.succeed(Component.noop),
        onSome: (measured) =>
            Effect.acquireRelease(Effect.succeed(host), (el) =>
                Effect.sync(() => {
                    el?.style.removeProperty(property);
                }),
            ).pipe(
                Effect.andThen(
                    Resize.observe(measured).pipe(
                        Stream.runForEach(({ height }) =>
                            Effect.sync(() => {
                                host?.style.setProperty(property, `${height}px`);
                            }),
                        ),
                    ),
                ),
                Effect.as(Component.noop),
            ),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const forms = Preference.of('AppShell', { schema: Schema.Record(Schema.String, Form), initial: {} });

const formOf = ({ forms: [initial, ...others] }: typeof Sidebar.Type, chosen: typeof Form.Type | undefined) => (chosen !== undefined && [initial, ...others].includes(chosen) ? chosen : initial);

const Frame = decorate(
    Html.component({ name: 'AppShell', props: Props, model: Schema.Struct({ overlay: Schema.NullOr(Schema.String), loading: Schema.Boolean }), message: Message, reads: { forms }, restore: false }).make({
        init: () => ({ overlay: null, loading: false }),
        onPropsChange: ({ current }, previous) => (current === previous.current ? undefined : Message.ChangedCurrent()),
        update: {
            ToggledOverlay: ($, { name, open }) => $.evolve({ overlay: (overlay) => (open ? name : Option.getOrNull(Option.filter(Option.fromNullOr(overlay), (current) => current !== name))) }),
            ChangedCurrent: ($) => $.evolve({ overlay: null }),
            ChangedLoading: ($, { loading }) => $.evolve({ loading }),
            ChangedForm: ($, { name }) => {
                const sidebar = $.props.sidebars[name];
                const change = (current: Record.ReadonlyRecord<string, typeof Form.Type>) => (sidebar === undefined ? current : { ...current, [name]: sidebar.forms[(sidebar.forms.indexOf(formOf(sidebar, current[name])) + 1) % sidebar.forms.length] ?? sidebar.forms[0] });
                return $.set($.model).run(forms.set(change));
            },
        },
        parts: (p, { overlay, loading }) => {
            const { path, loadingDelay, minimum, sidebars } = p.props;
            const idOf = (name: string) => p.id('sidebar', name);
            const formIn = (name: string) => Option.getOrUndefined(Option.map(Record.get(sidebars, name), (sidebar) => formOf(sidebar, p.reads.forms[name])));
            const [, layouts] = Array.mapAccum(Record.toEntries(sidebars), `100cqi - ${minimum}`, (room, [name, sidebar]) => {
                const form = formOf(sidebar, p.reads.forms[name]);
                const narrowest = sidebar.forms.includes('rail') ? 'var(--app-shell-rail)' : sidebar.width;
                const wide = `max(0, sign(${room} - ${sidebar.width}))`;
                const slim = `max(0, sign(${room} - ${narrowest}))`;
                const expanded = form === 'expanded' ? wide : '0';
                const rail = narrowest === sidebar.width || form === 'hidden' ? '0' : `(${slim} - ${expanded})`;
                const size = `(${expanded} * ${sidebar.width} + ${rail} * var(--app-shell-rail))`;
                return [`${room} - ${size}`, [name, { '--sidebar-width': sidebar.width, '--sidebar-size': `calc(${size})`, '--sidebar-fits': `calc(${wide})`, '--sidebar-expanded': `calc(${expanded})`, '--sidebar-rail': `calc(${rail})`, '--sidebar-narrow': `calc(1 - ${slim})` }]] as const;
            });
            const styles = Record.fromEntries(layouts);
            return {
                loading,
                formIn,
                sidebarHref: (name: string) => `#${idOf(name)}`,
                mainHref: `#${p.id('main')}`,
                root: p.part('div', (b) => b.attr('data-app-shell', '').onMount(Follow({ path, loadingDelay }))),
                header: p.part('header', (b) => b.attrs({ 'data-landmark': '', tabindex: '-1' })),
                footer: p.part('footer', (b) => b.attrs({ 'data-landmark': '', tabindex: '-1' })),
                main: p.part('main', (b) => b.attrs({ id: p.id('main'), 'data-landmark': '', tabindex: '-1' })),
                region: p.part('div', (b, name: string, column?: number) => b.style({ ...styles[name], '--column': column === undefined ? undefined : `${column}` })),
                sidebar: p.part('nav', (b, name: string) =>
                    b
                        .attrs({ id: idOf(name), 'data-landmark': '', 'data-form': formIn(name), tabindex: '-1' })
                        .popover('auto', overlay === name)
                        .on('toggle', ({ open }) => Message.ToggledOverlay({ name, open })),
                ),
                opener: p.part('button', (b, name: string) => b.attrs({ type: 'button', popovertarget: idOf(name) })),
                folder: p.part('button', (b, name: string) => b.attrs({ type: 'button', 'aria-controls': idOf(name), 'aria-expanded': `${formIn(name) === 'expanded'}` }).on('click', Message.ChangedForm({ name }))),
            };
        },
    }),
);

const LoadingLine = decorate(Progress);

const AppShell = Object.assign(
    <Msg, R = never>(
        h: Localized<Msg>,
        {
            key,
            current,
            path = 'address',
            header,
            pinned,
            sidebars = {},
            main,
            minimum = 'var(--measure)',
            loadingDelay = Duration.millis(500),
            fills = false,
            footer,
        }: {
            readonly key?: string;
            readonly current?: string | undefined;
            readonly path?: 'address' | 'own';
            readonly header?: View.Input<Msg, R> | ((shell: { readonly trigger: (name: string) => View.Input<Msg, R> }) => View.Input<Msg, R>);
            readonly pinned?: View.Input<Msg, R>;
            readonly sidebars?: Readonly<Record<string, SidebarOptions<Msg, R>>>;
            readonly main: View.Input<Msg, R>;
            readonly minimum?: string;
            readonly loadingDelay?: Duration.Input;
            readonly fills?: boolean;
            readonly footer?: View.Input<Msg, R>;
        },
    ) => {
        const text = texts(h.reads.locale);
        const entries = Record.toEntries(sidebars);
        const [starts, ends] = (['start', 'end'] as const).map((edge) => entries.filter(([, { side = 'start' }]) => side === edge));
        return Frame<Msg, R>(h, {
            ...(key !== undefined && { key }),
            props: { current, path, minimum, loadingDelay: Duration.fromInputUnsafe(loadingDelay), sidebars: Record.map(sidebars, ({ forms: allowed = ['expanded'] as const, width = '16rem' }) => ({ forms: allowed, width })) },
            view: (shell) => {
                const trigger = (name: string) =>
                    Array.fromNullishOr(sidebars[name]).map(({ label, side, narrow = 'drawer', forms: allowed = [] }) => {
                        const icon = () =>
                            Icon(
                                h,
                                [
                                    ['rect', { x: 3, y: 3, width: 18, height: 18, rx: 2 }],
                                    ['path', { d: side === 'end' ? 'M15 3v18' : 'M9 3v18' }],
                                ],
                                { directional: true },
                            );
                        return shell.region(h.div.key(`trigger ${name}`).attr('data-narrow', narrow), name).children(
                            shell
                                .opener(decorate(h.button, 'button', { shape: 'square', variant: 'ghost' }), name)
                                .attr('aria-label', label)
                                .children(icon()),
                            allowed.length > 1
                                ? shell
                                      .folder(decorate(h.button, 'button', { shape: 'square', variant: 'ghost' }), name)
                                      .attr('aria-label', label)
                                      .children(icon())
                                : undefined,
                        );
                    });
                const drawSidebars = (group: typeof entries = [], offset = 1) =>
                    group.map(([name, { label, side, narrow, children }], index) => shell.region(h.div.key(`sidebar ${name}`), name, index + offset).children(shell.sidebar(h.nav.attrs({ 'aria-label': label, 'data-side': side, 'data-narrow': narrow }), name).children(children)));
                const skipLink = (href: string, label: string) => h.a.attrs({ href, 'data-skip-link': '', 'data-visually-hidden': 'focusable' }).children(label);
                const headerContent = typeof header === 'function' ? header({ trigger }) : View.children<Msg>([...entries.map(([name]) => trigger(name)), header]);
                const mainColumn = (starts?.length ?? 0) + 1;
                return shell.root(h.div.attr('data-fills', fills ? '' : undefined)).children(
                    h.div.key('skip').children(
                        skipLink(shell.mainHref, text.skip).key('main'),
                        entries.map(([name, { label, narrow }]) => shell.region(h.div.key(name).attrs({ part: 'AppShell-skip', 'data-narrow': narrow }), name).children(skipLink(shell.sidebarHref(name), text.skipTo({ label })))),
                    ),
                    shell.loading ? LoadingLine(h, { key: 'loading', props: { value: null }, view: (progress) => progress.root(h.div.attr('part', 'AppShell-loading')).children(progress.label(h.span.attr('data-visually-hidden', '')).children(text.loading), progress.indicator(h.div)) }) : undefined,
                    header === undefined && entries.length === 0 ? undefined : shell.header(h.header.key('header')).children(headerContent),
                    pinned === undefined ? undefined : h.div.key('pinned').attrs({ part: 'AppShell-pinned', 'data-pinned': '' }).children(pinned),
                    h.div
                        .key('body')
                        .attr('part', 'AppShell-body')
                        .style({ gridTemplateColumns: [...Array.map(starts ?? [], () => 'auto'), 'minmax(0, 1fr)'].join(' ') })
                        .children(drawSidebars(starts), shell.main(h.main.key('main').style({ '--column': `${mainColumn}` })).children(main), drawSidebars(ends, mainColumn + 1)),
                    footer === undefined ? undefined : shell.footer(h.footer.key('footer')).children(footer),
                );
            },
        });
    },
    { sticky },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppShell };
