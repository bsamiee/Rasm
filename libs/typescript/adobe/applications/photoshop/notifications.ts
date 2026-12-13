import { Specifier } from '@rasm/object-model/specifier';
import { UxpHost } from '@rasm/uxp/host';
import { action } from 'adobe:photoshop';
import { Context, Effect, Function, Layer, Option, Record, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import type { Photoshop } from '#/scripting/application';

// --- [MODELS] --------------------------------------------------------------------------

const decodeDocumentEvent = Schema.decodeUnknownOption(Schema.Struct({ documentID: Schema.Int }));
const decodeModalState = Schema.decodeUnknownOption(
    Schema.Struct({
        level: Schema.Int,
        kind: Schema.optionalKey(Schema.Struct({ _enum: Schema.String, _value: Schema.String })),
        title: Schema.optionalKey(Schema.String),
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class Notifications extends Context.Service<Notifications>()('@rasm/photoshop/notifications', {
    make: Effect.gen(function* () {
        const entered = yield* SubscriptionRef.make<Record.ReadonlyRecord<string, string>>({});
        const track = (name: string, descriptor: unknown) =>
            decodeModalState(descriptor).pipe(
                Option.flatMap(({ level, kind, title }) => Option.map(Option.fromUndefinedOr(Option.fromUndefinedOr(kind).pipe(Option.map(Struct.get('_value')), Option.getOrUndefined) ?? title), (operation) => ({ level, operation }))),
                Option.match({ onNone: () => Effect.succeed(Result.failVoid), onSome: ({ level, operation }) => entered.pipe(SubscriptionRef.update(level > 0 ? Record.set(name, operation) : Record.remove(name)), Effect.as(Result.failVoid)) }),
            );
        const handlers: Record.ReadonlyRecord<string, typeof toEvent> = {
            open: toEvent,
            save: toEvent,
            close: toEvent,
            select: () => Effect.succeed(Result.failVoid),
            toolModalStateChanged: track,
            modalStateChanged: track,
        };
        const names = Record.keys(handlers);
        const changes = yield* UxpHost.listen<readonly [string, unknown]>(`notifications ${names.join(', ')}`, { add: (listener) => action.addNotificationListener(names, listener), remove: (listener) => action.removeNotificationListener(names, listener) }).pipe(
            Stream.mapEffect(([name, descriptor]) => Option.match(Record.get(handlers, name), { onNone: () => Effect.succeed(Result.failVoid), onSome: (handle) => handle(name, descriptor) })),
            Stream.share({ capacity: 'unbounded' }),
        );
        yield* changes.pipe(Stream.runDrain, Effect.tapCause(Effect.logError), Effect.forkScoped);
        return { events: Stream.filterMap(changes, Function.identity), changes, operations: entered.pipe(SubscriptionRef.get, Effect.map(Record.values)) };
    }),
}) {
    static readonly events = Stream.unwrap(Notifications.useSync(Struct.get('events')));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toEvent = (name: string, descriptor: unknown): Effect.Effect<Result.Result<{ readonly name: string; readonly target: Option.Option<string>; readonly detail: Option.Option<never> }, void>> =>
    Effect.succeed(
        Result.succeed({
            name,
            target: Option.map(decodeDocumentEvent(descriptor), ({ documentID }) => Specifier.make({ steps: [{ separator: '/', kind: 'document' satisfies keyof Photoshop['Service']['containment']['kinds'], selector: Specifier.Selector.cases.Key.make({ key: 'id', value: documentID }) }] }).path),
            detail: Option.none(),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const notificationsLayer = Layer.effect(Notifications, Notifications.make);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Notifications, notificationsLayer };
