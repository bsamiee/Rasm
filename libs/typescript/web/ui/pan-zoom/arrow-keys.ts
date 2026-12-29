import type { Point } from '@rasm/vector/primitives/point';
import { arrowDirection } from '@rasm/web-interaction/keyboard/arrow-direction';
import { SynchronousStream } from '@rasm/web-interaction/synchronous-stream';
import { Effect, Function, Option, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const arrowKeys = <A>(node: HTMLElement, read: (direction: Point, event: KeyboardEvent) => A | undefined) =>
    SynchronousStream.unwrap(
        SynchronousStream.listen<A>((send) =>
            Effect.map(Effect.abortSignal, (signal) => {
                node.addEventListener(
                    'keydown',
                    (event) => {
                        Record.get(arrowDirection, event.key).pipe(
                            Option.filter(() => !event.defaultPrevented && !event.ctrlKey && !event.metaKey && !event.altKey),
                            Option.flatMap((direction) => Option.fromUndefinedOr(read(direction, event))),
                            Option.match({
                                onNone: Function.constVoid,
                                onSome: (message) => {
                                    event.preventDefault();
                                    send(message);
                                },
                            }),
                        );
                    },
                    { signal },
                );
            }),
        ),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { arrowKeys };
