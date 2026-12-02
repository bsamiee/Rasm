import { format } from '@rasm/object-model/specifier.es5';
import { UxpHost } from '@rasm/uxp/plugin';
import { action } from 'adobe:photoshop';
import { Context, Effect, Function, Layer, Option, Record, Result, Schema, Stream, Struct, SubscriptionRef, UndefinedOr } from 'effect';
import type { Photoshop } from '#/scripting/application';

// --- [MODELS] --------------------------------------------------------------------------

const DocumentEvent = Schema.Struct({ documentID: Schema.Int });
const ModalState = Schema.Struct({
    level: Schema.Int,
    kind: Schema.optionalKey(Schema.Struct({ _enum: Schema.String, _value: Schema.String })),
    title: Schema.optionalKey(Schema.String),
});

// --- [SERVICES] ------------------------------------------------------------------------

class Notifications extends Context.Service<Notifications>()('@rasm/photoshop/events/notifications', {
    make: Effect.gen(function* () {
        const entered = yield* SubscriptionRef.make<Record.ReadonlyRecord<string, string>>({});
        const track = (name: string, descriptor: unknown) =>
            Option.match(
                Option.flatMap(Schema.decodeUnknownOption(ModalState)(descriptor), ({ level, kind, title }) => Option.map(Option.fromUndefinedOr(UndefinedOr.map(kind, Struct.get('_value')) ?? title), (operation) => ({ level, operation }))),
                { onNone: () => Effect.succeedNone, onSome: ({ level, operation }) => Effect.as(SubscriptionRef.update(entered, level > 0 ? Record.set(name, operation) : Record.remove(name)), Option.none()) },
            );
        const handlers: Record.ReadonlyRecord<string, typeof toEvent> = {
            open: toEvent,
            save: toEvent,
            close: toEvent,
            select: () => Effect.succeedNone,
            toolModalStateChanged: track,
            modalStateChanged: track,
        };
        const names = Record.keys(handlers);
        const changes = yield* UxpHost.listen<readonly [string, unknown]>(`notifications ${names.join(', ')}`, { add: (listener) => action.addNotificationListener(names, listener), remove: (listener) => action.removeNotificationListener(names, listener) }).pipe(
            Stream.mapEffect(([name, descriptor]) => Option.match(Record.get(handlers, name), { onNone: () => Effect.succeedNone, onSome: (handle) => handle(name, descriptor) })),
            Stream.share({ capacity: 'unbounded' }),
        );
        yield* changes.pipe(Stream.runDrain, Effect.tapCause(Effect.logError), Effect.forkScoped);
        return { events: Stream.filterMap(changes, (event) => Result.fromOption(event, Function.constVoid)), changes, operations: Effect.map(SubscriptionRef.get(entered), Record.values) };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
    static readonly events = Stream.unwrap(Notifications.useSync(Struct.get('events')));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toEvent = (name: string, descriptor: unknown) =>
    Effect.succeedSome({
        name,
        target: Option.map(Schema.decodeUnknownOption(DocumentEvent)(descriptor), ({ documentID }) => format({ steps: [{ separator: '/', kind: 'document' satisfies keyof Photoshop['Service']['containment']['kinds'], selector: { _tag: 'Key', key: 'id', value: documentID } }] })),
        detail: Option.none(),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Notifications };
