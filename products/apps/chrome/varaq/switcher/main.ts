import { ExtensionError } from '@rasm/web-extension/errors';
import { localize } from '@rasm/web-extension/localize';
import { Shortcut } from '@rasm/web-extension/shortcut';
import { Array, Cause, type Data, Deferred, Effect, Exit, Match, Option, Predicate, Queue, Record, type Scope, UndefinedOr } from 'effect';
import { Message } from '#/message';
import { Tabs } from '#/tabs';
import { Colors } from '#/theme/colors';

// --- [TYPES] ---------------------------------------------------------------------------

type Act = Effect.Effect<unknown, ExtensionError | Cause.Done<chrome.tabs.Tab | undefined>, Scope.Scope>;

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
        Effect.acquireRelease(Queue.unbounded<Act>(), Queue.shutdown),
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
    const indexed = yield* ExtensionError.call('search query', () => import('@rasm/search/query'), { _tag: 'Unavailable' }).pipe(
        Effect.map(({ Query }) => Query.default.index([...tabOf], ([, one]) => [one.title ?? '', hostname(one)])),
        Effect.cached,
    );
    const tab = (card = query.ariaActiveDescendantElement): chrome.tabs.Tab | undefined => (card === null ? undefined : tabOf.get(card));
    const select = (card: Element | null): void => {
        tabOf.keys().forEach((each) => {
            Object.assign(each, { ariaSelected: `${each === card}` });
        });
        query.ariaActiveDescendantElement = card;
        Array.fromNullishOr(tab(card)).forEach((found) => write(caption, { '.title': { textContent: found.title }, '.host': { textContent: hostname(found) }, '.icon': { src: favicon(found) } }));
    };
    const step = (by: number) =>
        Effect.sync(() => {
            const shown: readonly (Element | null)[] = [...cards.children];
            const card = shown.at((shown.indexOf(query.ariaActiveDescendantElement) + by) % shown.length) ?? null;
            select(card);
            cards.style.setProperty('--middle', `${shown.indexOf(card)}`);
        });
    const start = Effect.fnUntraced(function* (by: number) {
        select(cards.firstElementChild);
        yield* step(by);
        const text = browser.i18n.getMessage('matches', [`${cards.childElementCount}`, `${tabOf.size}`]);
        counter.textContent = text;
        return text;
    });
    const filter = Effect.gen(function* () {
        const ranked = (yield* indexed).rank(query.value);
        [...cards.children].forEach((card) => {
            rest.moveBefore(card, null);
        });
        ranked.forEach(([card]) => {
            cards.moveBefore(card, null);
        });
        const text = yield* start(Number(query.value === ''));
        query.ariaNotify(Array.match(ranked, { onEmpty: () => browser.i18n.getMessage('none'), onNonEmpty: () => text }));
    });
    const pin = (event: KeyboardEvent | MouseEvent): void => {
        query.readOnly &&= Shortcut.held(event);
    };
    const dismiss: Act = Cause.done(undefined);
    const choose: Act = Effect.filterOrFail(Effect.sync(tab), Predicate.isUndefined, Cause.Done);
    const toward = (by: number) => (query.value === '' ? step(document.documentElement.matches(':dir(rtl)') ? -by : by) : undefined);
    const bindings: Readonly<Record<string, (event: KeyboardEvent) => Act | undefined>> = {
        Enter: () => choose,
        Escape: () => Effect.suspend(() => (query.value === '' ? dismiss : Effect.sync(() => Object.assign(query, { value: '' })).pipe(Effect.andThen(filter)))),
        Tab: ({ shiftKey }) => step(shiftKey ? -1 : 1),
        ArrowDown: () => step(1),
        ArrowUp: () => step(-1),
        ArrowRight: () => toward(1),
        ArrowLeft: () => toward(-1),
    };
    const onMessage = (message: Message, _sender: chrome.runtime.MessageSender, respond: (stepped: boolean) => void) => {
        Match.value(message).pipe(
            Match.when({ _tag: 'Opened', key: KEY }, (incoming) => Deferred.doneUnsafe(opened, Exit.succeed(incoming))),
            Match.when({ _tag: 'Step' }, ({ by }) => respond(Queue.offerUnsafe(acts, step(by)))),
            Match.when({ _tag: 'Thumbnails', key: KEY }, ({ images }) =>
                Queue.offerUnsafe(
                    acts,
                    Effect.acquireRelease(
                        Effect.sync(() =>
                            tabOf
                                .entries()
                                .flatMap(([card, { url = '' }]) =>
                                    Array.fromNullishOr(images.get(url)).map((image) => {
                                        const src = URL.createObjectURL(image);
                                        write(card, { '.shot': { src } });
                                        return src;
                                    }),
                                )
                                .toArray(),
                        ),
                        (urls) => Effect.sync(() => urls.forEach((src) => URL.revokeObjectURL(src))),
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
        () => Effect.sync(() => browser.runtime.onMessage.removeListener(onMessage)),
    );
    yield* ExtensionError.call('ready message', () => browser.runtime.sendMessage<Message>(Message.Ready({ key: KEY })));
    const { host, by, held } = yield* Deferred.await(opened);
    yield* Effect.addFinalizer(() => Effect.ignoreCause(ExtensionError.call('close message', () => browser.tabs.sendMessage<Message>(host, Message.Close({ key: KEY })))));
    const [tabs, [{ accent, seed }, groups], layout] = yield* Effect.all([Tabs.recent(host), ExtensionError.call('sync colors and tab groups', () => Promise.all([browser.storage.sync.get<typeof Colors>(Colors), browser.tabGroups.query({})]), { _tag: 'Unreadable' }), keyboardLayout], { concurrency: 'unbounded' });
    const groupOf = new Map(groups.map((group) => [group.id, group]));
    const tabOf = new Map(
        tabs.flatMap((one) => {
            const card = document.importNode(template.content, true);
            write(card, {
                '.title': { textContent: one.title },
                '.icon': { src: favicon(one) },
                '.group': UndefinedOr.match(groupOf.get(one.groupId), { onUndefined: () => ({ hidden: true }), onDefined: ({ title, color }) => ({ textContent: title, style: `--color: ${color}` }) }),
                '.pin': { hidden: !one.pinned },
                '.audio': { hidden: one.audible !== true },
                '.asleep': { hidden: !(one.discarded || one.frozen) },
            });
            return [...card.children].map((child) => [child, one] as const);
        }),
    );
    cards.append(...tabOf.keys());
    yield* start(by);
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
            if (event.movementX !== 0 || event.movementY !== 0) {
                pin(event);
                Array.fromNullishOr(cardOf(event)).forEach((card) => {
                    Queue.offerUnsafe(
                        acts,
                        Effect.sync(() => select(card)),
                    );
                });
            }
        },
        onclick: (event) => {
            const card = cardOf(event);
            if (card !== null || event.target === document.documentElement) {
                Queue.offerUnsafe(acts, Cause.done(tab(card)));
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
    yield* Queue.take(acts).pipe(
        Effect.flatMap((act) => act.pipe(Effect.catchTag('ExtensionError', Effect.logWarning), Effect.catchDefect(Effect.logWarning))),
        Effect.forever,
        Effect.catchTag('Done', ({ value }) => Option.fromUndefinedOr(value).pipe(Option.map(Tabs.activate), Effect.transposeOption)),
    );
}).pipe(Effect.scoped, Effect.when(Effect.sync(() => globalThis.origin === location.origin)), Effect.ignoreCause({ log: 'Warn' }), Effect.runFork);
