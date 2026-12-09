import { ExtensionError } from '@rasm/web-extension/errors';
import { localize } from '@rasm/web-extension/localize';
import { Shortcut } from '@rasm/web-extension/shortcut';
import { Cause, type Data, Deferred, Effect, Exit, Match, Option, Predicate, Queue, Record } from 'effect';
import { Message } from '#/message';
import { Tabs } from '#/tabs';
import { Colors } from '#/theme/colors';

// --- [TYPES] ---------------------------------------------------------------------------

type Act = Effect.Effect<unknown, ExtensionError | Cause.Done<chrome.tabs.Tab | undefined>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEY = location.hash.slice(1);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostname = ({ url = '' }: chrome.tabs.Tab): string => URL.parse(url)?.hostname ?? '';

const favicon = ({ url = '' }: chrome.tabs.Tab): string => browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl: url, size: '64' }).toString()}`);

const write = (root: ParentNode, written: Readonly<Record<string, object>>): void => {
    Record.toEntries(written).forEach(([selector, properties]) => {
        root.querySelectorAll(selector).forEach((element) => {
            Object.assign(element, properties);
        });
    });
};

const cardOf = ({ target }: Event): Element | null => (target instanceof Element ? target.closest('#cards > .card') : null);

const keyboardLayout = Effect.succeed<unknown>(Reflect.get(navigator, 'keyboard')).pipe(
    Effect.filterOrFail((keyboard): keyboard is { readonly getLayoutMap: () => Promise<ReadonlyMap<string, string>> } => Predicate.hasProperty(keyboard, 'getLayoutMap') && Predicate.isFunction(keyboard.getLayoutMap)),
    Effect.flatMap((keyboard) => ExtensionError.call('keyboard layout map', () => keyboard.getLayoutMap(), { _tag: 'Unavailable' })),
    Effect.orElseSucceed(() => new Map<string, string>()),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

Effect.gen(function* () {
    localize(document.documentElement);
    const [acts, opened, { cards, rest, query, counter, caption, template }] = yield* Effect.all([
        Queue.unbounded<Act>(),
        Deferred.make<Data.TaggedEnum.Value<Message, 'Opened'>>(),
        Effect.all({
            cards: Effect.fromNullishOr(document.getElementById('cards')),
            rest: Effect.fromNullishOr(document.getElementById('rest')),
            query: Effect.fromNullishOr(document.querySelector('input')),
            counter: Effect.fromNullishOr(document.getElementById('count')),
            caption: Effect.fromNullishOr(document.getElementById('caption')),
            template: Effect.fromNullishOr(document.querySelector('template')),
        }),
    ]);
    const tabOf = new Map<Element, chrome.tabs.Tab>();
    const urls = new Set<string>();
    const indexed = yield* ExtensionError.call('search query', () => import('@rasm/search/query'), { _tag: 'Unavailable' }).pipe(
        Effect.map(({ Query }) => Query.default.index([...tabOf], ([, one]) => [one.title ?? '', hostname(one)])),
        Effect.cached,
    );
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
    const pin = (event: KeyboardEvent | MouseEvent): void => {
        query.readOnly &&= Shortcut.held(event);
    };
    const dismiss: Act = Cause.done(undefined);
    const choose: Act = Effect.suspend(() =>
        Option.fromUndefinedOr(tab()).pipe(
            Option.map((picked) => Cause.done(picked)),
            Effect.transposeOption,
        ),
    );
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
    const onMessage = (message: Message, _sender: chrome.runtime.MessageSender, respond: (stepped: boolean) => void) => {
        Match.value(message).pipe(
            Match.when({ _tag: 'Opened', key: KEY }, (incoming) => Deferred.doneUnsafe(opened, Exit.succeed(incoming))),
            Match.when({ _tag: 'Step' }, ({ by }) => {
                if (Queue.offerUnsafe(acts, step(by))) {
                    respond(true);
                }
            }),
            Match.when({ _tag: 'Thumbnails', key: KEY }, ({ images }) =>
                Queue.offerUnsafe(
                    acts,
                    Effect.sync(() =>
                        tabOf.forEach(({ url = '' }, card) => {
                            const image = images.get(url);
                            if (image !== undefined) {
                                const objectUrl = URL.createObjectURL(image);
                                urls.add(objectUrl);
                                write(card, { '.shot': { src: objectUrl } });
                            }
                        }),
                    ),
                ),
            ),
            Match.when({ _tag: 'Released', key: KEY }, () => Queue.offerUnsafe(acts, choose)),
            Match.when({ _tag: 'Close', key: KEY }, () => Queue.offerUnsafe(acts, dismiss)),
            Match.orElse(() => false),
        );
    };
    yield* Effect.acquireRelease(
        Effect.sync(() => browser.runtime.onMessage.addListener(onMessage)),
        () =>
            Effect.all(
                [
                    Queue.shutdown(acts),
                    Effect.sync(() => {
                        browser.runtime.onMessage.removeListener(onMessage);
                        urls.forEach((objectUrl) => URL.revokeObjectURL(objectUrl));
                        urls.clear();
                    }),
                ],
                { discard: true },
            ),
    );
    yield* ExtensionError.call('ready message', () => browser.runtime.sendMessage<Message>(Message.Ready({ key: KEY })));
    const { host, by, held } = yield* Deferred.await(opened);
    yield* Effect.gen(function* () {
        const [tabs, [{ accent, seed }, groups], layout] = yield* Effect.all([Tabs.recent(host), ExtensionError.call('sync colors and tab groups', () => Promise.all([browser.storage.sync.get<typeof Colors>(Colors), browser.tabGroups.query({})]), { _tag: 'Unreadable' }), keyboardLayout], { concurrency: 'unbounded' });
        tabs.flatMap((one) => {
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
            return [...card.children].map((child) => [child, one] as const);
        }).forEach(([child, one]) => {
            tabOf.set(child, one);
        });
        cards.append(...tabOf.keys());
        select(cards.firstElementChild);
        count();
        yield* step(by);
        query.readOnly = held;
        Object.assign(document.documentElement, { style: `--accent: ${accent}; --seed: ${seed}` });
        Object.assign(globalThis, {
            onfocus: () => query.focus(),
            onblur: () => Queue.offerUnsafe(acts, dismiss),
        } satisfies Partial<Window>);
        Object.assign(document, {
            onkeydown: (event) => {
                pin(event);
                const act = event.isComposing
                    ? undefined
                    : (bindings[event.key]?.(event) ??
                      Option.fromUndefinedOr(layout.get(event.code)).pipe(
                          Option.filter((typed) => query.readOnly && /^[\p{L}\p{Nd}]$/u.test(typed)),
                          Option.map((value) => {
                              Object.assign(query, { readOnly: false, value });
                              return filter;
                          }),
                          Option.getOrUndefined,
                      ));
                if (act !== undefined) {
                    event.preventDefault();
                    Queue.offerUnsafe(acts, act);
                }
            },
            onkeyup: (event) => {
                if (query.readOnly && !Shortcut.held(event)) {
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
        Queue.offerUnsafe(
            acts,
            ExtensionError.call('show message', () => browser.tabs.sendMessage<Message>(host, Message.Show({ key: KEY, seed, count: tabs.length }), { frameId: 0 })),
        );
        const chosen = yield* Queue.take(acts).pipe(
            Effect.flatMap((act) => act.pipe(Effect.catchTag('ExtensionError', Effect.logWarning), Effect.catchDefect(Effect.logWarning))),
            Effect.forever,
            Effect.catchTag('Done', ({ value }) => Effect.succeed(value)),
        );
        yield* Option.fromUndefinedOr(chosen).pipe(Option.map(Tabs.activate), Effect.transposeOption);
    }).pipe(Effect.ensuring(Effect.ignoreCause(ExtensionError.call('close message', () => browser.tabs.sendMessage<Message>(host, Message.Close({ key: KEY }))))));
}).pipe(Effect.scoped, Effect.when(Effect.sync(() => globalThis.origin === location.origin)), Effect.ignoreCause({ log: 'Warn' }), Effect.runFork);
