import { Gesture } from '@use-gesture/vanilla';
import { Boolean, Effect, Function, Number, Option, Queue, Record, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { holdsModifier } from '#/interaction/modifier';

// --- [TYPES] ---------------------------------------------------------------------------

type Action = typeof Action.Type;

// --- [MODELS] --------------------------------------------------------------------------

class State extends Schema.Opaque<State>()(Schema.Struct({ scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite })) {}
class Bounds extends Schema.Opaque<Bounds>()(Schema.Struct({ minScale: Schema.Finite, maxScale: Schema.Finite })) {}
const Action = UiSchema.TaggedEnum({ Pan: { dx: Schema.Finite, dy: Schema.Finite }, Scale: { factor: Schema.Finite }, Reset: {} });
const initial = State.make({ scale: 1, x: 0, y: 0 });
const defaultBounds = Bounds.make({ minScale: 1, maxScale: 4 });
const step = Math.exp(0.3);

// --- [OPERATIONS] ----------------------------------------------------------------------

const offerWhen = <A>(queue: Queue.Enqueue<A>, condition: boolean, make: () => A) => Boolean.match(condition, { onFalse: Function.constVoid, onTrue: () => Queue.offerUnsafe(queue, make()) });

const reduce = (state: State, action: Action, bounds: Bounds = defaultBounds): State =>
    Action.match(action, {
        Pan: ({ dx, dy }) => State.make({ scale: state.scale, x: state.x + dx, y: state.y + dy }),
        Scale: ({ factor }) => State.make({ ...state, scale: Number.clamp(state.scale * factor, { minimum: bounds.minScale, maximum: bounds.maxScale }) }),
        Reset: () => initial,
    });

const style = (state: State) => ({ touchAction: 'none', transform: `translate3d(${state.x}px, ${state.y}px, 0) scale(${state.scale})` });

const gestures = (node: HTMLElement) =>
    Stream.callback<Action>((queue) =>
        Effect.gen(function* () {
            const signal = yield* Effect.abortSignal;
            node.addEventListener(
                'keydown',
                (event) => {
                    const shift = 1 - 1 / step;
                    const actions: Record.ReadonlyRecord<string, Action> = {
                        '+': Action.Scale({ factor: step }),
                        '=': Action.Scale({ factor: step }),
                        '-': Action.Scale({ factor: 1 / step }),
                        '0': Action.Reset(),
                        ArrowLeft: Action.Pan({ dx: node.clientWidth * shift, dy: 0 }),
                        ArrowRight: Action.Pan({ dx: -node.clientWidth * shift, dy: 0 }),
                        ArrowUp: Action.Pan({ dx: 0, dy: node.clientHeight * shift }),
                        ArrowDown: Action.Pan({ dx: 0, dy: -node.clientHeight * shift }),
                    };
                    Record.get(actions, event.key).pipe(
                        Option.filter(() => !holdsModifier(event)),
                        Option.match({
                            onNone: Function.constVoid,
                            onSome: (action) => {
                                event.preventDefault();
                                Queue.offerUnsafe(queue, action);
                            },
                        }),
                    );
                },
                { signal },
            );
            return yield* Effect.acquireRelease(
                Effect.sync(
                    () =>
                        new Gesture(
                            node,
                            {
                                onDrag: ({ delta: [dx, dy], pinching }) => offerWhen(queue, pinching !== true && (dx !== 0 || dy !== 0), () => Action.Pan({ dx, dy })),
                                onPinch: ({ first, offset: [scale], memo }) => {
                                    const previous = Number.isNumber(memo) ? memo : scale;
                                    offerWhen(queue, !first && previous > 0 && scale > 0, () => Action.Scale({ factor: scale / previous }));
                                    return scale;
                                },
                                onWheel: ({ delta: [, dy], ctrlKey }) => offerWhen(queue, !ctrlKey && dy !== 0, () => Action.Scale({ factor: Math.exp(-dy * 0.002) })),
                            },
                            { drag: { pointer: { touch: true } }, pinch: { pointer: { touch: true }, preventDefault: true }, wheel: { preventDefault: true }, eventOptions: { passive: false } },
                        ),
                ),
                (gesture) => Effect.sync(() => gesture.destroy()),
            );
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Viewport = { State, Bounds, Action, initial, defaultBounds, step, reduce, style, gestures, Mount: Mount.makeStream('Viewport', {}, gestures) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Viewport };
