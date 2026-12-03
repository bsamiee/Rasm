import { Deferred, Effect, Predicate, Queue, Schema } from 'effect';
import { Colors } from '#/colors';
import { localize } from '#/locale';
import { Message } from '#/message';
import { Tabs } from '#/tabs';
import { Thumbnails } from '#/thumbnails';

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEY = location.hash.slice(1);

// --- [MODELS] --------------------------------------------------------------------------

const Keyboard = Schema.declare((value): value is { readonly getLayoutMap: () => Promise<ReadonlyMap<string, string>> } => Predicate.hasProperty(value, 'getLayoutMap') && Predicate.isFunction(value.getLayoutMap));

// --- [SERVICES] ------------------------------------------------------------------------

const opened = Deferred.makeUnsafe<typeof Message.cases.Opened.Type>();
const released = Deferred.makeUnsafe<void>();
const chosen = Deferred.makeUnsafe<chrome.tabs.Tab | undefined>();
const acts = Effect.runSync(Queue.unbounded<(shown: ReturnType<typeof strip>) => Effect.Effect<unknown, Schema.SchemaError>>());

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTCOME]

const choose = (tab?: chrome.tabs.Tab): void => {
    Deferred.doneUnsafe(chosen, Effect.succeed(tab));
};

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

// --- [STRIP]

const views = Effect.all({
    cards: Effect.fromNullishOr(document.querySelector<HTMLElement>('#cards')),
    rest: Effect.fromNullishOr(document.querySelector<Element>('#rest')),
    query: Effect.fromNullishOr(document.querySelector('input')),
    caption: Effect.fromNullishOr(document.querySelector<Element>('#caption')),
    template: Effect.fromNullishOr(document.querySelector('template')),
});

const strip = ({ cards, rest, query, caption, template }: Effect.Success<typeof views>, tabs: readonly chrome.tabs.Tab[], groups: readonly chrome.tabGroups.TabGroup[]) => {
    const tabOf = new Map(
        tabs.flatMap((tab) => {
            const group = groups.find(({ id }) => id === tab.groupId);
            const card = document.importNode(template.content, true);
            write(card, {
                '.title': { textContent: tab.title },
                '.icon': { src: favicon(tab) },
                '.group': group === undefined ? { hidden: true } : { textContent: group.title, style: `--color: ${group.color}` },
                '.pin': { hidden: !tab.pinned },
                '.audio': { hidden: tab.audible !== true },
                '.asleep': { hidden: !(tab.discarded || tab.frozen) },
            });
            return Array.from(card.children, (child) => [child, tab] as const);
        }),
    );
    const selected = (): number => [...cards.children].findIndex(({ ariaSelected }) => ariaSelected === 'true');
    const tab = (card = cards.children[selected()]): chrome.tabs.Tab | undefined => card && tabOf.get(card);
    const select = (card: Element | undefined): void => {
        const found = card && tabOf.get(card);
        tabOf.keys().forEach((each) => {
            Object.assign(each, { ariaSelected: `${each === card}` });
        });
        Object.assign(query, { ariaActiveDescendantElement: card ?? null });
        write(caption, found === undefined ? {} : { '.title': { textContent: found.title }, '.host': { textContent: hostname(found) }, '.icon': { src: favicon(found) } });
    };
    const step = (by: number): void => {
        const shown = [...cards.children];
        select(shown.at((selected() + by) % shown.length));
        cards.style.setProperty('--middle', `${selected()}`);
    };
    const count = (): string => {
        const text = browser.i18n.getMessage('matches', [`${cards.childElementCount}`, `${tabOf.size}`]);
        write(document, { '#count': { textContent: text } });
        return text;
    };
    cards.append(...tabOf.keys());
    select(cards.children[0]);
    count();
    return {
        tab,
        select,
        step,
        filter: Effect.gen(function* () {
            const { Query } = yield* Effect.promise(() => import('@rasm/search/query'));
            const ranked = Query.rank(query.value, [...tabOf], ([, one]) => [one.title ?? '', hostname(one)]);
            [...cards.children].forEach((card) => {
                rest.moveBefore(card, null);
            });
            ranked.forEach(([card]) => {
                cards.moveBefore(card, null);
            });
            select(cards.children[0]);
            step(Number(query.value === ''));
            const text = count();
            query.ariaNotify(ranked.length === 0 ? browser.i18n.getMessage('none') : text);
        }),
        shoot: Effect.map(Thumbnails.of(tabs.map(({ url = '' }) => url)), (images) =>
            [...tabOf.keys()].forEach((card, index) => {
                const image = images[index];
                write(card, image === undefined ? {} : { '.shot': { src: URL.createObjectURL(image) } });
            }),
        ),
    };
};

// --- [EVENTS]

const cardOf = ({ target }: Event): Element | null => (target instanceof Element ? target.closest('.card') : null);

const unheld = ({ altKey, ctrlKey, metaKey }: KeyboardEvent | MouseEvent): boolean => !(altKey || ctrlKey || metaKey);

const listen = ({ query }: Effect.Success<typeof views>, { tab, select, step }: ReturnType<typeof strip>, signal: AbortSignal): void => {
    const toward = document.dir === 'rtl' ? -1 : 1;
    const keys: Readonly<Record<string, (event: KeyboardEvent) => void>> = {
        Enter: () => {
            const picked = tab();
            if (picked !== undefined) {
                choose(picked);
            }
        },
        Escape: () => {
            if (query.value === '') {
                choose();
            } else {
                Object.assign(query, { value: '' });
                Queue.offerUnsafe(acts, ({ filter }) => filter);
            }
        },
        Tab: ({ shiftKey }) => step(shiftKey ? -1 : 1),
        ArrowDown: () => step(1),
        ArrowUp: () => step(-1),
    };
    const caretless: typeof keys = { ArrowRight: () => step(toward), ArrowLeft: () => step(-toward) };
    const pin = (event: KeyboardEvent | MouseEvent): void => {
        Object.assign(query, { readOnly: query.readOnly && !unheld(event) });
    };
    addEventListener('blur', () => choose(), { signal });
    document.addEventListener(
        'keyup',
        (event) => {
            if (unheld(event)) {
                Deferred.doneUnsafe(released, Effect.void);
            }
        },
        { signal },
    );
    document.addEventListener(
        'keydown',
        (event) => {
            pin(event);
            const act = keys[event.key] ?? (query.value === '' ? caretless[event.key] : undefined);
            if (act !== undefined && !event.isComposing) {
                event.preventDefault();
                act(event);
            } else if (query.readOnly) {
                Queue.offerUnsafe(
                    acts,
                    Effect.fnUntraced(function* ({ filter }) {
                        const keyboard = yield* Schema.decodeUnknownEffect(Keyboard)(Reflect.get(navigator, 'keyboard'));
                        const layout = yield* Effect.promise(() => keyboard.getLayoutMap());
                        const typed = layout.get(event.code) ?? '';
                        if (/^[\p{L}\p{Nd}]$/u.test(typed)) {
                            Object.assign(query, { readOnly: false, value: typed });
                            yield* filter;
                        }
                    }),
                );
            }
        },
        { signal },
    );
    document.addEventListener('pointerdown', pin, { signal });
    document.addEventListener(
        'pointermove',
        (event) => {
            if (event.movementX !== 0 || event.movementY !== 0) {
                pin(event);
                const card = cardOf(event);
                if (card !== null) {
                    select(card);
                }
            }
        },
        { signal },
    );
    document.addEventListener(
        'click',
        (event) => {
            const card = cardOf(event);
            if (card !== null || event.target === document.documentElement) {
                choose(card === null ? undefined : tab(card));
            }
        },
        { signal },
    );
    document.addEventListener(
        'input',
        () => {
            Queue.offerUnsafe(acts, ({ filter }) => filter);
        },
        { signal },
    );
};

// --- [SESSION]

const serve = Effect.fnUntraced(
    function* ({ host, by, held }: typeof Message.cases.Opened.Type) {
        const view = yield* views;
        const [tabs, [factor, { accent, seed }, groups]] = yield* Effect.all([Tabs.recent(host), Effect.promise(() => Promise.all([browser.tabs.getZoom(host), browser.storage.sync.get<typeof Colors>(Colors), browser.tabGroups.query({})]))], { concurrency: 'unbounded' });
        const shown = strip(view, tabs, groups);
        const show = (zoom: number) => Effect.promise(() => browser.tabs.sendMessage<typeof Message.Type, boolean>(host, Message.cases.Show.make({ key: KEY, zoom, seed, count: tabs.length }), { frameId: 0 }));
        Object.assign(view.query, { readOnly: held });
        shown.step(by);
        Object.assign(document.documentElement, { style: `--accent: ${accent}; --seed: ${seed}` });
        document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
        listen(view, shown, yield* Effect.abortSignal);
        browser.tabs.onZoomChange.addListener(({ tabId, newZoomFactor }) => {
            if (tabId === host) {
                Queue.offerUnsafe(acts, () => show(newZoomFactor));
            }
        });
        yield* Queue.take(acts).pipe(
            Effect.flatMap((act) => Effect.ignoreCause(act(shown), { log: 'Warn' })),
            Effect.forever,
            Effect.forkChild,
        );
        yield* Effect.forkChild(Effect.ignoreCause(shown.shoot, { log: 'Warn' }));
        yield* Deferred.await(released).pipe(
            Effect.map(() => (view.query.readOnly ? choose(shown.tab()) : undefined)),
            Effect.forkChild,
        );
        if (yield* show(factor)) {
            view.query.focus();
        } else {
            choose();
        }
        const tab = yield* Deferred.await(chosen);
        if (tab !== undefined) {
            yield* Tabs.activate(tab);
        }
    },
    Effect.scoped,
    (served, { host }) => Effect.ensuring(served, Effect.ignoreCause(Effect.promise(() => browser.tabs.sendMessage(host, Message.cases.Close.make({ key: KEY }))))),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

localize();

browser.runtime.onMessage.addListener((message: unknown, _sender, respond) => {
    if (Message.guards.Released(message) && message.key === KEY) {
        Deferred.doneUnsafe(released, Effect.void);
    }
    if (Message.guards.Opened(message) && message.key === KEY) {
        Deferred.doneUnsafe(opened, Effect.succeed(message));
    }
    if (Message.guards.Step(message) && Deferred.isDoneUnsafe(opened) && !Deferred.isDoneUnsafe(chosen)) {
        Queue.offerUnsafe(acts, ({ step }) => Effect.sync(() => step(message.by)));
        respond(true);
    }
});

Effect.promise(() => browser.runtime.sendMessage(Message.cases.Ready.make({ key: KEY }))).pipe(Effect.andThen(Deferred.await(opened)), Effect.flatMap(serve), Effect.ignoreCause({ log: 'Warn' }), Effect.runFork);
