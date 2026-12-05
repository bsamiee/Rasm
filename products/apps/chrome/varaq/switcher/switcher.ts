import { Cause, type Data, Effect, Match, Predicate, Queue } from 'effect';
import { Colors } from '#/colors';
import { localize } from '#/locale';
import type { Message } from '#/message';
import { Tabs } from '#/tabs';

// --- [TYPES] ---------------------------------------------------------------------------

type Act = Effect.Effect<unknown, Cause.Done<chrome.tabs.Tab | undefined>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEY = location.hash.slice(1);

// --- [SERVICES] ------------------------------------------------------------------------

const acts = Effect.runSync(Queue.unbounded<Act>());
const tabOf = new Map<Element, chrome.tabs.Tab>();
const indexed = Effect.runSync(
    Effect.cached(
        Effect.promise(() => import('@rasm/search/query')).pipe(
            Effect.map(({ Query }) => Query.index([...tabOf], ([, one]) => [one.title ?? '', hostname(one)])),
        ),
    ),
);
const { cards, rest, query, counter, caption, template } = Effect.runSync(
    Effect.all({
        cards: Effect.fromNullishOr(document.getElementById('cards')),
        rest: Effect.fromNullishOr(document.getElementById('rest')),
        query: Effect.fromNullishOr(document.querySelector('input')),
        counter: Effect.fromNullishOr(document.getElementById('count')),
        caption: Effect.fromNullishOr(document.getElementById('caption')),
        template: Effect.fromNullishOr(document.querySelector('template')),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CARDS]

const hostname = ({ url = '' }: chrome.tabs.Tab): string => URL.parse(url)?.hostname ?? '';

const favicon = ({ url = '' }: chrome.tabs.Tab): string => Object.assign(new URL(browser.runtime.getURL('_favicon/')), { search: new URLSearchParams({ pageUrl: url, size: '64' }).toString() }).href;

const write = (root: ParentNode, written: Readonly<Record<string, object>>): void => {
    Object.entries(written).forEach(([selector, properties]) => {
        root.querySelectorAll(selector).forEach((element) => {
            Object.assign(element, properties);
        });
    });
};

const draw = (images: ReadonlyMap<string, Blob>): void =>
    tabOf.forEach(({ url = '' }, card) => {
        const image = images.get(url);
        write(card, image === undefined ? {} : { '.shot': { src: URL.createObjectURL(image) } });
    });

// --- [STRIP]

const tab = (card = query.ariaActiveDescendantElement): chrome.tabs.Tab | undefined => (card === null ? undefined : tabOf.get(card));

const select = (card: Element | null): void => {
    const found = tab(card);
    tabOf.keys().forEach((each) => {
        Object.assign(each, { ariaSelected: `${each === card}` });
    });
    query.ariaActiveDescendantElement = card;
    write(caption, found === undefined ? {} : { '.title': { textContent: found.title }, '.host': { textContent: hostname(found) }, '.icon': { src: favicon(found) } });
};

const step = (by: number) =>
    Effect.sync(() => {
        const shown: readonly (Element | null)[] = [...cards.children];
        const card = shown.at((shown.indexOf(query.ariaActiveDescendantElement) + by) % shown.length) ?? null;
        select(card);
        cards.style.setProperty('--middle', `${shown.indexOf(card)}`);
    });

const count = (): string => {
    const text = browser.i18n.getMessage('matches', [`${cards.childElementCount}`, `${tabOf.size}`]);
    counter.textContent = text;
    return text;
};

const filter = Effect.gen(function* () {
    const ranked = (yield* indexed).rank(query.value);
    [...cards.children].forEach((card) => {
        rest.moveBefore(card, null);
    });
    ranked.forEach(([card]) => {
        cards.moveBefore(card, null);
    });
    select(cards.firstElementChild);
    yield* step(Number(query.value === ''));
    const text = count();
    query.ariaNotify(ranked.length === 0 ? browser.i18n.getMessage('none') : text);
});

// --- [ACTS]

const holds = ({ altKey, ctrlKey, metaKey }: KeyboardEvent | MouseEvent): boolean => altKey || ctrlKey || metaKey;

const pin = (event: KeyboardEvent | MouseEvent): void => {
    query.readOnly &&= holds(event);
};

const dismiss: Act = Cause.done(undefined);

const choose: Act = Effect.suspend(() => {
    const picked = tab();
    return picked === undefined ? Effect.void : Cause.done(picked);
});

const toward = (by: number) => step(document.documentElement.matches(':dir(rtl)') ? -by : by);

const bindings: Readonly<Record<string, (event: KeyboardEvent) => Act | undefined>> = {
    Enter: () => choose,
    Escape: () =>
        Effect.suspend(() => {
            const shown = query.value;
            query.value = '';
            return shown === '' ? dismiss : filter;
        }),
    Tab: ({ shiftKey }) => step(shiftKey ? -1 : 1),
    ArrowDown: () => step(1),
    ArrowUp: () => step(-1),
    ArrowRight: () => (query.value === '' ? toward(1) : undefined),
    ArrowLeft: () => (query.value === '' ? toward(-1) : undefined),
};

// --- [EVENTS]

const mapped = (keyboard: unknown): keyboard is { readonly getLayoutMap: () => Promise<ReadonlyMap<string, string>> } => Predicate.hasProperty(keyboard, 'getLayoutMap') && Predicate.isFunction(keyboard.getLayoutMap);

const keyboardLayout = Effect.succeed<unknown>(Reflect.get(navigator, 'keyboard')).pipe(
    Effect.filterOrFail(mapped),
    Effect.flatMap((keyboard) => Effect.promise(() => keyboard.getLayoutMap())),
    Effect.catchCause(() => Effect.succeed(new Map<string, string>())),
);

const cardOf = ({ target }: Event): Element | null => (target instanceof Element ? target.closest('#cards > .card') : null);

const listen = (layout: ReadonlyMap<string, string>): void => {
    Object.assign(globalThis, {
        onfocus: () => query.focus(),
        onblur: () => Queue.offerUnsafe(acts, dismiss),
    } satisfies Partial<Window>);
    Object.assign(document, {
        onkeydown: (event) => {
            pin(event);
            const act = event.isComposing ? undefined : bindings[event.key]?.(event);
            const letter = layout.get(event.code) ?? '';
            if (act !== undefined) {
                event.preventDefault();
                Queue.offerUnsafe(acts, act);
            } else if (query.readOnly && /^[\p{L}\p{Nd}]$/u.test(letter)) {
                event.preventDefault();
                Object.assign(query, { readOnly: false, value: letter });
                Queue.offerUnsafe(acts, filter);
            }
        },
        onkeyup: (event) => {
            if (query.readOnly && !holds(event)) {
                event.preventDefault();
                Queue.offerUnsafe(acts, choose);
            }
        },
        onpointerdown: pin,
        onpointermove: (event) => {
            const card = cardOf(event);
            if (event.movementX !== 0 || event.movementY !== 0) {
                pin(event);
                if (card !== null) {
                    Queue.offerUnsafe(
                        acts,
                        Effect.sync(() => select(card)),
                    );
                }
            }
        },
        onclick: (event) => {
            const card = cardOf(event);
            if (card !== null || event.target === document.documentElement) {
                Queue.offerUnsafe(acts, Cause.done(card === null ? undefined : tabOf.get(card)));
            }
        },
        oninput: () => {
            Queue.offerUnsafe(acts, filter);
        },
    } satisfies Partial<Document>);
};

// --- [SESSION]

const serve = Effect.fnUntraced(
    function* ({ host, by, held }: Data.TaggedEnum.Value<Message, 'Opened'>) {
        browser.runtime.onMessage.addListener((message: Message, _sender, respond: (stepped: boolean) => void) => {
            if (Predicate.isTagged(message, 'Step') && Queue.offerUnsafe(acts, step(message.by))) {
                respond(true);
            }
        });
        const [tabs, [zoom, { accent, seed }, groups], layout] = yield* Effect.all([Tabs.recent(host), Effect.promise(() => Promise.all([browser.tabs.getZoom(host), browser.storage.sync.get<typeof Colors>(Colors), browser.tabGroups.query({})])), keyboardLayout], { concurrency: 'unbounded' });
        const show = (factor: number) =>
            Queue.offerUnsafe(
                acts,
                Effect.promise(() => browser.tabs.sendMessage<Message>(host, { _tag: 'Show', key: KEY, zoom: factor, seed, count: tabs.length }, { frameId: 0 })),
            );
        tabs.forEach((one) => {
            const group = groups.find(({ id }) => id === one.groupId);
            const card = document.importNode(template.content, true);
            write(card, {
                '.title': { textContent: one.title },
                '.icon': { src: favicon(one) },
                '.group': group === undefined ? { hidden: true } : { textContent: group.title, style: `--color: ${group.color}` },
                '.pin': { hidden: !one.pinned },
                '.audio': { hidden: one.audible !== true },
                '.asleep': { hidden: !(one.discarded || one.frozen) },
            });
            [...card.children].forEach((child) => {
                tabOf.set(child, one);
            });
        });
        cards.append(...tabOf.keys());
        select(cards.firstElementChild);
        count();
        yield* step(by);
        query.readOnly = held;
        Object.assign(document.documentElement, { style: `--accent: ${accent}; --seed: ${seed}` });
        listen(layout);
        browser.tabs.onZoomChange.addListener(({ tabId, newZoomFactor }) => {
            if (tabId === host) {
                show(newZoomFactor);
            }
        });
        show(zoom);
        const { value: chosen } = yield* Queue.take(acts).pipe(
            Effect.flatMap((act) => Effect.catchDefect(act, Effect.logWarning)),
            Effect.forever,
            Effect.flip,
            Effect.ensuring(Queue.shutdown(acts)),
        );
        if (chosen !== undefined) {
            yield* Tabs.activate(chosen);
        }
    },
    (served, { host }) => Effect.ensuring(served, Effect.ignoreCause(Effect.promise(() => browser.tabs.sendMessage<Message>(host, { _tag: 'Close', key: KEY })))),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

if (globalThis.origin === location.origin) {
    localize();
    browser.runtime.onMessage.addListener((message: Message) => {
        Match.value(message).pipe(
            Match.when({ _tag: 'Opened', key: KEY }, (opened) => {
                Effect.runFork(Effect.ignoreCause(serve(opened), { log: 'Warn' }));
            }),
            Match.when({ _tag: 'Thumbnails', key: KEY }, ({ images }) =>
                Queue.offerUnsafe(
                    acts,
                    Effect.sync(() => draw(images)),
                ),
            ),
            Match.when({ _tag: 'Released', key: KEY }, () => Queue.offerUnsafe(acts, choose)),
            Match.when({ _tag: 'Close', key: KEY }, () => Queue.offerUnsafe(acts, dismiss)),
            Match.orElse(() => false),
        );
    });
    await browser.runtime.sendMessage<Message>({ _tag: 'Ready', key: KEY });
}
