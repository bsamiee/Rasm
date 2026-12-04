import { type Data, Effect, Option, SynchronizedRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { open } from '#/content-script?injection';
import type { Message } from '#/message';
import { Tabs } from '#/tabs';
import { Thumbnails } from '#/thumbnails';

// --- [TYPES] ---------------------------------------------------------------------------

type Opened = Data.TaggedEnum.Value<Message, 'Opened'>;

// --- [SERVICES] ------------------------------------------------------------------------

const opening = SynchronizedRef.makeUnsafe(Option.none<Opened>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const close = (host: number, key: string) => Effect.ignoreCause(Effect.promise(() => browser.tabs.sendMessage<Message>(host, { _tag: 'Close', key })));

const go = Effect.fnUntraced(function* (host: number, by: number) {
    const tabs = yield* Tabs.recent(host);
    const target = tabs.at((by > 0 && tabs[0]?.id !== host ? by - 1 : by) % tabs.length);
    if (target !== undefined) {
        yield* Tabs.activate(target);
    }
});

const release = (key: string) =>
    SynchronizedRef.updateEffect(
        opening,
        Effect.fnUntraced(function* (pending) {
            const ended = Option.filter(pending, (one) => one.key === key);
            if (Option.isNone(ended)) {
                return pending;
            }
            const { host, by } = ended.value;
            yield* Tabs.current.pipe(
                Effect.flatMap((current) => (current?.id === host ? go(host, by) : Effect.void)),
                Effect.ignoreCause({ log: 'Warn' }),
            );
            yield* close(host, key);
            return Option.none();
        }),
    );

const launch = ({ key, host, held }: Opened) => Effect.promise(() => browser.scripting.executeScript({ target: { tabId: host, allFrames: true }, func: open, args: [key, held], injectImmediately: true })).pipe(Effect.ignoreCause, Effect.andThen(release(key)));

const press = (by: number, held: boolean) =>
    SynchronizedRef.modifyEffect(
        opening,
        Effect.fnUntraced(function* (pending) {
            const stepped = yield* Effect.promise(() => browser.runtime.sendMessage<Message, unknown>({ _tag: 'Step', by })).pipe(Effect.catchDefect(() => Effect.succeed(false)));
            if (stepped === true) {
                return [Effect.void, pending] as const;
            }
            const { id: host = browser.tabs.TAB_ID_NONE, url = '' } = (yield* Tabs.current) ?? {};
            if (host === browser.tabs.TAB_ID_NONE || URL.parse(url)?.protocol === 'view-source:') {
                return [go(host, by), pending] as const;
            }
            if (Option.isSome(pending) && pending.value.host === host) {
                return [Effect.void, Option.some({ ...pending.value, by: pending.value.by + by })] as const;
            }
            const opened: Opened = { _tag: 'Opened', key: SecureRandom.uuidV4Unsafe(), host, by, held };
            return [Effect.andThen(Option.match(pending, { onNone: () => Effect.void, onSome: (one) => close(one.host, one.key) }), launch(opened)), Option.some(opened)] as const;
        }),
    ).pipe(Effect.flatten);

const ready = Effect.fnUntraced(function* (port: chrome.runtime.Port) {
    const asked = yield* SynchronizedRef.modify(opening, (pending) => [Option.filter(pending, ({ key }) => key === port.name), Option.filter(pending, ({ key }) => key !== port.name)]);
    if (Option.isNone(asked)) {
        yield* close(port.sender?.tab?.id ?? browser.tabs.TAB_ID_NONE, port.name);
    } else {
        port.postMessage(asked.value);
        port.postMessage({ _tag: 'Thumbnails', images: yield* Thumbnails.stored } satisfies Message);
    }
});

const Session = { press, release, ready };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Session };
