import { Array, Effect, Option, Predicate, Schema, String } from 'effect';
import * as IcoCodec from '#/containers/ico';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import { Renderer } from '#/node/renderer';
import type { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const isDimension = Schema.is(IcoCodec.Ico.Dimension);

// --- [OPERATIONS] ----------------------------------------------------------------------

const labelOf = (subject?: string, fallback: Option.Option<string> = Option.none()): string => Option.getOrElse(Option.firstSomeOf([Option.filter(Option.fromUndefinedOr(subject?.trim()), String.isNonEmpty), fallback]), () => 'ico');

const frameWithinLimit = Frame.matchOrElse(
    {
        Intrinsic: () => true,
        Contain: ({ width, height }) => width <= IcoCodec.Ico.maxDimension && height <= IcoCodec.Ico.maxDimension,
    },
    ({ width }) => width <= IcoCodec.Ico.maxDimension,
);

const render = Effect.fn('Ico.render')(function* (
    source: Master | Icon,
    options?: {
        readonly sizes?: readonly number[];
        readonly theme?: Theme;
        readonly frame?: (size: number) => Frame;
        readonly dpi?: number;
        readonly subject?: string;
    },
) {
    const renderer = yield* Renderer;
    const { sizes = [16, 32, 48], theme, frame: buildFrame, dpi, subject } = options ?? {};
    const master = Icon.resolve(source);
    const label = labelOf(
        subject,
        Option.orElse(master.sourcePath, () => master.baseDir),
    );
    yield* Effect.filterOrFail(Effect.succeed(sizes), (list) => list.length > 0, IconographyError.of({ _tag: 'Unsupported', detail: 'ico requires at least one size' }, label));
    yield* Option.match(Array.findFirst(sizes, Predicate.not(isDimension)), {
        onNone: () => Effect.void,
        onSome: (invalidSize) => IconographyError.of({ _tag: 'Unsupported', detail: `ico size ${invalidSize} must be an integer in 1..${IcoCodec.Ico.maxDimension}` }, label)(),
    });
    const frames = yield* Effect.forEach(Array.dedupe(sizes), (size) =>
        Effect.try({
            try: () => buildFrame?.(size) ?? Frame.square(Icon.resolve(source, size), size),
            catch: IconographyError.of({ _tag: 'Unsupported', detail: `invalid ico frame for ${size}px` }, label),
        }),
    );
    yield* Effect.filterOrFail(Effect.succeed(frames), (list) => list.every(frameWithinLimit), IconographyError.of({ _tag: 'Unsupported', detail: `ico frame exceeds ${IcoCodec.Ico.maxDimension}px` }, label));
    const renderOptions = {
        ...(theme === undefined ? {} : { theme }),
        ...(dpi === undefined ? {} : { dpi }),
    };
    const pngs = yield* Effect.forEach(frames, (frame) => renderer.png(source, { ...renderOptions, frame }), { concurrency: 'unbounded' });
    return yield* IcoCodec.Ico.encode(pngs, label);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ico = {
    Dimension: IcoCodec.Ico.Dimension,
    maxDimension: IcoCodec.Ico.maxDimension,
    encode: IcoCodec.Ico.encode,
    decode: IcoCodec.Ico.decode,
    render,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ico };
