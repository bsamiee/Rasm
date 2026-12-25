import { Effect, MutableRef, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ locked: Schema.Boolean, accelerated: Schema.optional(Schema.Boolean) });

const Event = UiSchema.TaggedEnum({ Locked: {}, Moved: { x: Schema.Finite, y: Schema.Finite, time: Schema.Finite }, Released: { reason: Schema.Literals(['requested', 'browser', 'hidden']) }, Refused: { name: Schema.String } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const request = (node: HTMLElement, options?: PointerLockOptions) => Effect.tryPromise({ try: () => Promise.try(() => node.requestPointerLock(options)), catch: (cause) => (cause instanceof DOMException ? cause.name : 'UnknownError') });

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    Stream.unwrap(
        Effect.gen(function* () {
            const document = node.ownerDocument;
            const latest = MutableRef.make(args);
            const holds = () => document.pointerLockElement === node;
            const exit = Effect.sync(() => document.exitPointerLock());
            const lock = ({ accelerated = false }: typeof Args.Type) =>
                request(node, { unadjustedMovement: !accelerated }).pipe(
                    Effect.catchIf(
                        (name) => name === 'NotSupportedError',
                        () => request(node),
                    ),
                    Effect.match({ onFailure: (name) => [Event.Refused({ name })], onSuccess: () => [] }),
                );
            const released = () => {
                const cause = document.visibilityState === 'hidden' ? 'hidden' : 'browser';
                return Event.Released({ reason: MutableRef.get(latest).locked ? cause : 'requested' });
            };
            yield* Effect.addFinalizer(() => Effect.when(exit, Effect.sync(holds)));
            return Stream.mergeAll<typeof Event.Type, never, never>(
                [
                    changes.pipe(
                        Stream.tap((next) => Effect.sync(() => MutableRef.set(latest, next))),
                        Stream.filter(({ locked }) => locked !== holds()),
                        Stream.flatMap((next) => Stream.fromIterableEffect(next.locked ? lock(next) : Effect.as(exit, []))),
                    ),
                    Stream.fromEventListener(document, 'pointerlockchange').pipe(
                        Stream.map(holds),
                        Stream.changes,
                        Stream.tap((isLocked) => (isLocked && !MutableRef.get(latest).locked ? exit : Effect.void)),
                        Stream.map((isLocked) => (isLocked ? Event.Locked() : released())),
                    ),
                    Stream.fromEventListener<MouseEvent>(node, 'mousemove').pipe(
                        Stream.filter(({ movementX, movementY }) => holds() && (movementX !== 0 || movementY !== 0)),
                        Stream.map(({ movementX, movementY, timeStamp }) => Event.Moved({ x: movementX, y: movementY, time: timeStamp })),
                    ),
                ],
                { concurrency: 'unbounded' },
            );
        }),
    );

const PointerLock = Object.assign(Mount.makeStream('PointerLock', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PointerLock };
