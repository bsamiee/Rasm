import { Effect, Exit, Option, SynchronizedRef } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { open } from '#/content-script?injection';
import { Message } from '#/message';
import { Tabs } from '#/tabs';
import { Thumbnails } from '#/thumbnails';

// --- [SERVICES] ------------------------------------------------------------------------

const opening = SynchronizedRef.makeUnsafe(Option.none<typeof Message.cases.Opened.Type>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const take = (key: string) => SynchronizedRef.modify(opening, (pending) => [Option.filter(pending, (one) => one.key === key), Option.filter(pending, (one) => one.key !== key)]);

const close = ({ host, key }: typeof Message.cases.Opened.Type) => Effect.ignoreCause(Effect.promise(() => browser.tabs.sendMessage(host, Message.cases.Close.make({ key }))));

const go = Effect.fnUntraced(function* (host: number, by: number) {
    const tabs = yield* Tabs.recent(host);
    const target = tabs.at((by > 0 && tabs[0]?.id !== host ? by - 1 : by) % tabs.length);
    if (target !== undefined) {
        yield* Tabs.activate(target);
    }
});

const release = Effect.fnUntraced(function* (key: string) {
    const taken = yield* take(key);
    if (Option.isSome(taken)) {
        const { host, by } = taken.value;
        yield* Tabs.current.pipe(
            Effect.flatMap((current) => (Option.exists(current, ({ id }) => id === host) ? go(host, by) : Effect.void)),
            Effect.ensuring(close(taken.value)),
        );
    }
});

const launch = ({ key, host, held }: typeof Message.cases.Opened.Type) => Effect.promise(() => browser.scripting.executeScript({ target: { tabId: host, allFrames: true }, func: open, args: [key, held], injectImmediately: true })).pipe(Effect.exit, Effect.andThen(release(key)));

const press = (by: number, held: boolean) =>
    SynchronizedRef.modifyEffect(
        opening,
        Effect.fnUntraced(function* (pending) {
            const stepped = yield* Effect.exit(Effect.promise(() => browser.runtime.sendMessage<typeof Message.Type, unknown>(Message.cases.Step.make({ by }))));
            if (Exit.isSuccess(stepped) && stepped.value === true) {
                return [Effect.void, pending] as const;
            }
            const current = yield* Tabs.current;
            if (Option.isNone(current) || current.value.id === undefined) {
                return [go(browser.tabs.TAB_ID_NONE, by), pending] as const;
            }
            const { id: host } = current.value;
            if (Option.isSome(pending) && pending.value.host === host) {
                return [Effect.void, Option.some(Message.cases.Opened.make({ ...pending.value, by: pending.value.by + by }))] as const;
            }
            const opened = Message.cases.Opened.make({ key: SecureRandom.uuidV4Unsafe(), host, by, held });
            return [Effect.andThen(Effect.transposeOption(Option.map(pending, close)), launch(opened)), Option.some(opened)] as const;
        }),
    ).pipe(Effect.flatten);

const ready = Effect.fnUntraced(function* (key: string) {
    const taken = yield* take(key);
    if (Option.isSome(taken)) {
        yield* Effect.promise(() => browser.runtime.sendMessage(taken.value));
        const images = yield* Thumbnails.stored;
        yield* Effect.promise(() => browser.runtime.sendMessage(Message.cases.Thumbnails.make({ key, images })));
    }
});

const Session = { press, release, ready };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Session };
