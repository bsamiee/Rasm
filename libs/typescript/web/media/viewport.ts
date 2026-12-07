import { Gesture } from '@use-gesture/vanilla';
import { Effect, Function, Number, Option, Queue, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type ViewportAction = typeof Action.Type;

// --- [MODELS] --------------------------------------------------------------------------

class State extends Schema.Opaque<State>()(Schema.Struct({ scale: Schema.Finite, x: Schema.Finite, y: Schema.Finite })) {}
class Bounds extends Schema.Opaque<Bounds>()(Schema.Struct({ minScale: Schema.Finite, maxScale: Schema.Finite })) {}
const Action = UiSchema.TaggedEnum({ Pan: { dx: Schema.Finite, dy: Schema.Finite }, Scale: { factor: Schema.Finite }, Reset: {} });

// --- [CONSTANTS] -----------------------------------------------------------------------

const INITIAL = State.make({ scale: 1, x: 0, y: 0 });
const DEFAULT_BOUNDS = Bounds.make({ minScale: 1, maxScale: 4 });

// --- [OPERATIONS] ----------------------------------------------------------------------

const offerWhen = <A>(queue: Queue.Enqueue<A>, condition: boolean, make: () => A): void =>
    Option.match(Option.liftPredicate(condition, Function.identity), {
        onNone: Function.constVoid,
        onSome: () => {
            Queue.offerUnsafe(queue, make());
        },
    });

const reduce = (state: State, action: ViewportAction, bounds: Bounds = DEFAULT_BOUNDS): State =>
    Action.match(action, {
        Pan: ({ dx, dy }) => State.make({ scale: state.scale, x: state.x + dx, y: state.y + dy }),
        Scale: ({ factor }) => State.make({ ...state, scale: Number.clamp(state.scale * factor, { minimum: bounds.minScale, maximum: bounds.maxScale }) }),
        Reset: () => INITIAL,
    });

const style = (state: State, options: { readonly reducedMotion?: boolean | undefined } = {}) => ({
    touchAction: 'none',
    transform: `translate3d(${state.x}px, ${state.y}px, 0) scale(${state.scale})`,
    ...(options.reducedMotion === true ? {} : { transition: 'transform 120ms ease-out' }),
});

const gestures = (node: HTMLElement): Stream.Stream<ViewportAction> =>
    Stream.callback<ViewportAction>((queue) =>
        Effect.acquireRelease(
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
        ),
    );

const MountGestures = Mount.makeStream('MediaViewport', {}, gestures);

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaViewport = { State, Bounds, Action, initial: INITIAL, defaultBounds: DEFAULT_BOUNDS, reduce, style, gestures, Mount: MountGestures } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaViewport };
