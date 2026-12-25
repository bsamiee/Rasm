import manifest from '@rasm/web-ui/package.json' with { type: 'json' };
import { Array, Duration, Effect, Option, Queue, Schedule, Schema, Stream } from 'effect';
import { Command, Component, Subscription, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const eventType = `${manifest.name}/eventType`;

const lifetime = Duration.seconds(10);

const retryInterval = Duration.millis(50);

// --- [TYPES] ---------------------------------------------------------------------------

const Announcement = Schema.Struct({ text: Schema.String, urgent: Schema.optionalKey(Schema.Boolean), delay: Schema.optionalKey(Schema.Duration) });

const Entry = Schema.Struct({ id: Schema.Int, text: Schema.String, urgent: Schema.Boolean });

const Message = UiSchema.TaggedEnum({ Announced: { announcement: Announcement }, DelayElapsed: { id: Schema.Int }, Expired: { id: Schema.Int } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownOption(Schema.toType(Announcement));

const untilVisible = Stream.suspend(() =>
    Stream.concat(
        Stream.succeed(document.visibilityState),
        Stream.map(Stream.fromEventListener(document, 'visibilitychange'), () => document.visibilityState),
    ),
).pipe(
    Stream.filter((visibility) => visibility === 'visible'),
    Stream.runHead,
);

const Announce = Command.make('Announcer.Announce', { args: Announcement.fields }, (detail) =>
    Effect.sync(() => !globalThis.dispatchEvent(new CustomEvent(eventType, { detail, cancelable: true }))).pipe(Effect.repeat({ until: (isReceived) => isReceived, schedule: Schedule.spaced(retryInterval), times: Duration.toMillis(lifetime) / Duration.toMillis(retryInterval) }), Effect.as(Component.noop)),
);

const Wait = Command.make('Announcer.Wait', { args: { duration: Schema.Duration, message: Message } }, ({ duration, message }) => Effect.as(Effect.sleep(duration), message));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Announcer = Object.assign(
    Html.component({ name: 'Announcer', model: Schema.Struct({ nextId: Schema.Int, pending: Schema.Option(Entry), entries: Schema.Array(Entry) }), message: Message }).make({
        init: () => ({ nextId: 0, pending: Option.none(), entries: [] }),
        subscriptions: () => [
            Subscription.make(
                'Announcer.Announced',
                Stream.callback<typeof Message.Type>((queue) =>
                    Effect.acquireRelease(
                        Effect.sync(() => {
                            const controller = new AbortController();
                            const onAnnounce = (event: Event) => {
                                event.preventDefault();
                                const announcement = event instanceof CustomEvent ? decode(event.detail) : Option.none();
                                Option.map(announcement, (detail) => Queue.offerUnsafe(queue, Message.Announced({ announcement: detail })));
                            };
                            globalThis.addEventListener(eventType, onAnnounce, { signal: controller.signal });
                            return controller;
                        }),
                        (controller) => Effect.sync(() => controller.abort()),
                    ),
                ).pipe(Stream.mapEffect((message) => Effect.as(untilVisible, message))),
            ),
        ],
        update: {
            Announced: ($, { announcement: { text, urgent = false, delay } }) => {
                const entry = { id: $.model.nextId, text, urgent };
                const next = $.evolve({ nextId: entry.id + 1 });
                return delay === undefined ? next.evolve({ entries: Array.append(entry) }).run(Wait.make({ duration: lifetime, message: Message.Expired({ id: entry.id }) })) : next.evolve({ pending: Option.some(entry) }).run(Wait.make({ duration: delay, message: Message.DelayElapsed({ id: entry.id }) }));
            },
            DelayElapsed: ($, { id }) =>
                Option.match(
                    Option.filter($.model.pending, (entry) => entry.id === id),
                    { onNone: () => $.model, onSome: (entry) => $.evolve({ pending: Option.none(), entries: Array.append(entry) }).run(Wait.make({ duration: lifetime, message: Message.Expired({ id }) })) },
                ),
            Expired: ($, { id }) => $.evolve({ entries: Array.filter((entry) => entry.id !== id) }),
        },
        view: (h, { entries }) =>
            h.div.attr('data-visually-hidden', '').children(
                [false, true].map((urgent) =>
                    h.div
                        .key(`${urgent}`)
                        .attrs({ 'aria-live': urgent ? 'assertive' : 'polite', 'aria-atomic': 'false', 'aria-relevant': 'additions' })
                        .children(entries.filter((entry) => entry.urgent === urgent).map(({ id, text }) => h.p.key(`${id}`).children(text))),
                ),
            ),
    }),
    { say: Announce.make },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Announcer };
