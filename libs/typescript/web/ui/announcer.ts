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

const Entry = Schema.Struct({ id: Schema.Int, text: Announcement.fields.text, urgent: Schema.Boolean });

const Message = UiSchema.TaggedEnum({ Announced: { announcement: Announcement }, Expired: { id: Entry.fields.id } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownOption(Schema.toType(Announcement));

const untilVisible = Effect.suspend(() =>
    document.visibilityState === 'visible'
        ? Effect.void
        : Stream.fromEventListener(document, 'visibilitychange').pipe(
              Stream.filter(() => document.visibilityState === 'visible'),
              Stream.runHead,
              Effect.asVoid,
          ),
);

const Announce = Command.make('Announcer.Announce', { args: Announcement.fields }, (detail) =>
    Effect.sync(() => !globalThis.dispatchEvent(new CustomEvent(eventType, { detail, cancelable: true }))).pipe(Effect.repeat({ until: (isReceived) => isReceived, schedule: Schedule.spaced(retryInterval), times: Duration.toMillis(lifetime) / Duration.toMillis(retryInterval) }), Effect.as(Component.noop)),
);

const Delay = Command.make('Announcer.Delay', { args: { ...Announcement.fields, delay: Schema.Duration }, mode: 'switch' }, ({ delay, ...announcement }) => Effect.as(Effect.sleep(delay), Message.Announced({ announcement })));

const Expire = Command.make('Announcer.Expire', { args: { id: Entry.fields.id } }, (entry) => Effect.as(Effect.sleep(lifetime), Message.Expired(entry)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Announcer = Object.assign(
    Html.component({ name: 'Announcer', model: Schema.Struct({ nextId: Schema.Int, entries: Schema.Array(Entry) }), message: Message }).make({
        init: () => ({ nextId: 0, entries: [] }),
        subscriptions: () => [
            Subscription.make(
                'Announcer.Announced',
                Stream.callback<typeof Message.Type>((queue) =>
                    Effect.map(Effect.abortSignal, (signal) => {
                        globalThis.addEventListener(
                            eventType,
                            (event) => {
                                event.preventDefault();
                                const announcement = event instanceof CustomEvent ? decode(event.detail) : Option.none();
                                Option.map(announcement, (detail) => Queue.offerUnsafe(queue, Message.Announced({ announcement: detail })));
                            },
                            { signal },
                        );
                    }),
                ).pipe(Stream.mapEffect((message) => Effect.as(untilVisible, message))),
            ),
        ],
        update: {
            Announced: ($, { announcement: { text, urgent = false, delay } }) => {
                const entry = { id: $.model.nextId, text, urgent };
                return delay === undefined ? $.evolve({ nextId: entry.id + 1, entries: Array.append(entry) }).run(Expire.make({ id: entry.id })) : $.run(Delay.make({ text, urgent, delay }));
            },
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
