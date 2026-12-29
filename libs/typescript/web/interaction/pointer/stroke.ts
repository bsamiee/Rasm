import { Array, Schema, type Stream, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { CoordinateSpace } from '#/coordinate-space';
import { Point } from '#/point';
import { Move } from '#/pointer/move';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const buttons = { barrel: 2, eraser: 32 };

// --- [TYPES] ---------------------------------------------------------------------------

const Tool = Schema.Literals(['pen', 'eraser', 'touch', 'mouse']);

const Sample = Schema.Struct({ ...Point.fields, time: Schema.Finite, pressure: Schema.Finite, altitude: Schema.Finite, azimuth: Schema.Finite, twist: Schema.Finite, tangentialPressure: Schema.Finite, barrel: Schema.Boolean });

const Event = UiSchema.TaggedEnum({
    Began: { tool: Tool, device: Schema.Int, samples: Schema.NonEmptyArray(Sample) },
    Moved: { samples: Schema.NonEmptyArray(Sample), predicted: Schema.Array(Sample) },
    Ended: { sample: Sample },
    Cancelled: { reason: Move.Event.cases.Cancelled.fields.reason },
    Hovered: { tool: Tool, sample: Sample },
});

const Args = Schema.Struct({ tools: Schema.optional(Schema.Array(Tool)), hover: Schema.optional(Schema.Boolean), disabled: Schema.optional(Schema.Boolean) });

interface Drawing {
    readonly space: CoordinateSpace;
    readonly pointerId?: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toolOf = ({ pointerType, buttons: held }: PointerEvent): typeof Tool.Type => {
    const hand = pointerType === 'touch' ? 'touch' : 'mouse';
    const tip = (held & buttons.eraser) === 0 ? 'pen' : 'eraser';
    return pointerType === 'pen' ? tip : hand;
};

const sampleOf = (event: PointerEvent, map: DOMMatrixReadOnly): typeof Sample.Type => {
    const { clientX, clientY, timeStamp, pointerType, pressure, altitudeAngle, azimuthAngle, twist, tangentialPressure, buttons: held } = event;
    const { x, y } = map.transformPoint({ x: clientX, y: clientY });
    return { x, y, time: timeStamp, pressure: pointerType === 'mouse' ? 1 : pressure, altitude: altitudeAngle, azimuth: azimuthAngle, twist, tangentialPressure, barrel: (held & buttons.barrel) !== 0 };
};

const samplesOf = (event: PointerEvent, map: DOMMatrixReadOnly) => Array.match(event.getCoalescedEvents(), { onEmpty: () => Array.of(sampleOf(event, map)), onNonEmpty: Array.map((each) => sampleOf(each, map)) });

const stop = ({ space, pointerId }: Drawing, reason: typeof Event.cases.Cancelled.fields.reason.Type) => UndefinedOr.map(pointerId, () => ({ state: { space }, emit: [Event.Cancelled({ reason })], consume: reason === 'escape' }));

const interrupt = (drawing: Drawing, { pointerId }: PointerEvent) => (drawing.pointerId === pointerId ? stop(drawing, 'interrupted') : undefined);

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const draws = (event: PointerEvent, { tools = Tool.literals, disabled = false }: typeof Args.Type) => !disabled && tools.includes(toolOf(event));
    const begin = (event: PointerEvent) => {
        const space = new CoordinateSpace(node);
        return { state: { space, pointerId: event.pointerId }, emit: [Event.Began({ tool: toolOf(event), device: event.persistentDeviceId, samples: samplesOf(event, space.fromClient()) })] };
    };
    const move = (drawing: Drawing, event: PointerEvent) => {
        const map = drawing.space.fromClient();
        return { state: drawing, emit: [Event.Moved({ samples: samplesOf(event, map), predicted: event.getPredictedEvents().map((each) => sampleOf(each, map)) })] };
    };
    return track<typeof Args.Type, Drawing, typeof Event.Type>(
        {
            initial: { space: new CoordinateSpace(node) },
            listeners: [
                [
                    node,
                    {
                        pointerdown: ({ pointerId }, event, now) => (pointerId === undefined && draws(event, now) ? begin(event) : undefined),
                        pointermove: (drawing, event, now) => {
                            const hovers = drawing.pointerId === undefined && now.hover === true && event.buttons === 0 && draws(event, now);
                            const above = hovers ? { state: drawing, emit: [Event.Hovered({ tool: toolOf(event), sample: sampleOf(event, drawing.space.fromClient()) })] } : undefined;
                            return drawing.pointerId === event.pointerId ? move(drawing, event) : above;
                        },
                        pointerup: ({ space, pointerId }, event) => (pointerId === event.pointerId ? { state: { space }, emit: [Event.Ended({ sample: sampleOf(event, space.fromClient()) })] } : undefined),
                        pointercancel: interrupt,
                        lostpointercapture: interrupt,
                        selectstart: (drawing) => (drawing.pointerId === undefined ? undefined : { state: drawing, consume: true }),
                        touchmove: (drawing, { cancelable }) => (drawing.pointerId !== undefined && cancelable ? { state: drawing, consume: true } : undefined),
                    },
                    { passive: false },
                ],
                [node.ownerDocument, { keydown: (drawing, { key }) => (key === 'Escape' ? stop(drawing, 'escape') : undefined) }, { capture: true }],
                [node.ownerDocument.defaultView ?? globalThis.window, { blur: (drawing) => stop(drawing, 'blur') }],
            ],
            onFlush: (drawing, { disabled }) => (disabled === true ? stop(drawing, 'disabled') : undefined),
            draw: ({ pointerId }, before, { tools = Tool.literals, disabled = false }) => {
                node.style.setProperty('touch-action', !disabled && tools.includes('touch') ? 'pinch-zoom' : null);
                UndefinedOr.map(pointerId === before.pointerId ? undefined : pointerId, (id) => node.setPointerCapture(id));
            },
            clear: () => {
                node.style.removeProperty('touch-action');
            },
        },
        args,
        changes,
    );
};

const Stroke = Object.assign(Mount.makeStream('Stroke', { args: Args }, stream), { Args, Tool, Sample, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stroke };
