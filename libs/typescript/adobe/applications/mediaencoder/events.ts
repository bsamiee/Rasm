import { ObjectModelError } from '@rasm/object-model/errors';
import { HostObject } from '@rasm/object-model/host-object';
import { Array, Effect, Exit, Option, Predicate, Schema, Stream, Struct } from 'effect';
import { MediaEncoder } from '#/scripting/application';

// --- [TYPES] ---------------------------------------------------------------------------

class Payload extends Schema.Opaque<Payload>()(Schema.Struct({ jobId: Schema.optionalKey(Schema.String), status: Schema.optionalKey(Schema.Int), isOkToMoveFile: Schema.optionalKey(Schema.Boolean) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEmitter = Schema.decodeUnknownEffect(HostObject({ subscribeToEvent: HostObject.Callable, addEventListener: HostObject.Callable, removeEventListener: HostObject.Callable }));
const decodePayload = Schema.decodeUnknownEffect(Payload);

const listen = (select: (service: MediaEncoder['Service']) => readonly [() => unknown, Array.NonEmptyReadonlyArray<string>]) =>
    Stream.unwrap(
        MediaEncoder.use(
            Effect.fnUntraced(function* (service) {
                const [instance, names] = select(service);
                const emitter = yield* Effect.try({ try: instance, catch: ObjectModelError.refused(`event source of ${names.join(', ')}`) }).pipe(Effect.flatMap(decodeEmitter));
                yield* Effect.forEach(names, (name) => {
                    const refused = ObjectModelError.refused(`subscribeToEvent ${name}`);
                    return Effect.try({ try: (): unknown => emitter.subscribeToEvent(name), catch: refused }).pipe(
                        Effect.filterOrFail(
                            (subscribed) => subscribed === true,
                            () => refused(),
                        ),
                        Effect.exit,
                    );
                }).pipe(Effect.flatMap(Exit.asVoidAll));
                return Stream.mergeAll(
                    Array.map(names, (name) => Stream.map(Stream.fromEventListener(emitter, name), (event) => [name, event] as const)),
                    { concurrency: 'unbounded' },
                ).pipe(
                    Stream.mapEffect(
                        Effect.fnUntraced(function* ([name, event]) {
                            const { jobId, ...detail } = yield* decodePayload(event);
                            return {
                                name,
                                target: Option.fromUndefinedOr(jobId).pipe(
                                    Option.flatMap(Option.liftThrowable((id: string): unknown => service.RenderQueue.getJob(id))),
                                    Option.filter(Predicate.isObject),
                                    Option.flatMap((job) => service.containment.reference(job)),
                                    Option.map(Struct.get('specifier')),
                                ),
                                detail: Option.liftPredicate(detail, (held) => Array.isReadonlyArrayNonEmpty(Struct.keys(held))),
                            };
                        }),
                    ),
                );
            }),
        ),
    );
const events = Stream.merge(
    listen(({ RenderQueue }) => [() => RenderQueue.getInstance(), [RenderQueue.RENDER_QUEUE_STATUS_CHANGED, RenderQueue.NEXT_JOB_ENCODING_EVENT, RenderQueue.MEDIA_ITEM_CREATED_EVENT, RenderQueue.ENCODE_COMPLETE_EVENT]]),
    listen(({ WatchFolder }) => [() => WatchFolder.getInstance(), [WatchFolder.WATCH_FOLDER_ENCODER_STATUS_CHANGED]]),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { events };
