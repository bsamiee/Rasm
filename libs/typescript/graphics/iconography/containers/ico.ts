import { getArrayCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec, getU8Codec, getU16Codec, getU32Codec } from '@solana/codecs';
import { Array, Bytes, Effect, Option, Order, Schema, String } from 'effect';
import { Png } from '#/containers/png';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import type { Palette } from '#/palette';
import { Renderer } from '#/renderer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_SIZES = [16, 32, 48] as const;
const HEADER_SIZE = 6;
const MAX_DIMENSION = 256;
const MAX_COUNT = 0xff_ff;
const MAX_UINT32 = 0xff_ff_ff_ff;
const SAMPLES_PER_PIXEL = {
    [Png.colorType.Grayscale]: 1,
    [Png.colorType.Truecolor]: 3,
    [Png.colorType.Indexed]: 1,
    [Png.colorType.GrayscaleAlpha]: 2,
    [Png.colorType.TruecolorAlpha]: 4,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Dimension = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: MAX_DIMENSION }));
const decodeDimension = Schema.decodeUnknownOption(Dimension);
const IcoEntry = getStructCodec([
    ['width', getU8Codec()],
    ['height', getU8Codec()],
    ['colorCount', getU8Codec()],
    ['reserved', getU8Codec()],
    ['planes', getU16Codec()],
    ['bitCount', getU16Codec()],
    ['size', getU32Codec()],
    ['offset', getU32Codec()],
]);
const IcoDirectory = getHiddenPrefixCodec(getArrayCodec(IcoEntry, { size: getU16Codec(), requireSizePrefix: true }), [getConstantCodec(Uint8Array.fromHex('00000100'))]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const labelOf = (subject?: string) => Option.getOrElse(Option.filter(Option.fromUndefinedOr(subject?.trim()), String.isNonEmpty), () => 'ico');

const readIcoPng = (png: Uint8Array, subject: string) =>
    Png.read(png, 'ico', subject, (width, height) => (width > MAX_DIMENSION || height > MAX_DIMENSION ? IconographyError.of({ _tag: 'Unsupported', detail: `ico entry ${width}x${height} outside 1..${MAX_DIMENSION}` }, subject)() : Effect.void)).pipe(Effect.map((header) => ({ ...header, png })));

const decodeEntry = (bytes: Uint8Array, label: string) =>
    Effect.fnUntraced(function* ({ index, expectedWidth, expectedHeight, size, offset }: { readonly index: number; readonly expectedWidth: number; readonly expectedHeight: number; readonly size: number; readonly offset: number }) {
        const entry = yield* readIcoPng(bytes.slice(offset, offset + size), label);
        if (entry.width !== expectedWidth || entry.height !== expectedHeight) {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: `ico entry ${index} dimension mismatch` }, label)();
        }
        return entry;
    });

const frameWithinLimit = Frame.match({
    Intrinsic: () => true,
    PixelGrid: ({ width }) => width <= MAX_DIMENSION,
    OpticalPad: ({ width }) => width <= MAX_DIMENSION,
    Contain: ({ width, height }) => width <= MAX_DIMENSION && height <= MAX_DIMENSION,
});

const encode = Effect.fn('Ico.encode')(function* (images: readonly Uint8Array[], subject?: string) {
    const label = labelOf(subject);
    if (images.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico requires at least one image' }, label)();
    }
    if (images.length > MAX_COUNT) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico entry count ${images.length} exceeds ${MAX_COUNT}` }, label)();
    }
    const parsed = yield* Effect.forEach(images, (png) => readIcoPng(png, label), { concurrency: 'unbounded' });
    const seen = new Set<string>();
    let total = HEADER_SIZE + IcoEntry.fixedSize * parsed.length;
    for (const { width, height, png } of parsed) {
        const key = `${width}x${height}`;
        if (seen.has(key)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `duplicate ico entry ${key}` }, label)();
        }
        seen.add(key);
        total += png.byteLength;
    }
    if (total > MAX_UINT32) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico exceeds 4 GiB limit' }, label)();
    }
    let dataOffset = HEADER_SIZE + IcoEntry.fixedSize * parsed.length;
    const directoryEntries = parsed.map(({ width, height, bitDepth, colorType, png }) => {
        const entry = {
            width: width === MAX_DIMENSION ? 0 : width,
            height: height === MAX_DIMENSION ? 0 : height,
            colorCount: colorType === Png.colorType.Indexed && bitDepth < 8 ? 1 << bitDepth : 0,
            reserved: 0,
            planes: 1,
            bitCount: bitDepth * SAMPLES_PER_PIXEL[colorType],
            size: png.byteLength,
            offset: dataOffset,
        };
        dataOffset += png.byteLength;
        return entry;
    });
    const directory = IcoDirectory.encode(directoryEntries);
    return Bytes.concat([new Uint8Array(directory.buffer, directory.byteOffset, directory.byteLength), ...parsed.map(({ png }) => png)]);
});

const decode = Effect.fn('Ico.decode')(function* (bytes: Uint8Array, subject?: string) {
    const label = labelOf(subject);
    const [rawEntries, directoryEnd] = yield* Effect.try({
        try: () => IcoDirectory.read(bytes, 0),
        catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid ico header' }, label),
    });
    if (rawEntries.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid ico header' }, label)();
    }
    const headers = yield* Effect.forEach(rawEntries, (entry, index) => {
        if (entry.size === 0 || entry.offset < directoryEnd || entry.offset + entry.size > bytes.byteLength) {
            return IconographyError.of({ _tag: 'Unreadable', detail: `invalid ico entry ${index} bounds` }, label)();
        }
        return Effect.succeed({
            index,
            expectedWidth: entry.width === 0 ? MAX_DIMENSION : entry.width,
            expectedHeight: entry.height === 0 ? MAX_DIMENSION : entry.height,
            size: entry.size,
            offset: entry.offset,
        });
    });
    const sortedSpans = Array.sortWith(headers, ({ offset }) => offset, Order.Number);
    if (Array.window(sortedSpans, 2).some(([left, right]) => right.offset < left.offset + left.size)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'overlapping ico entries' }, label)();
    }
    const decoded = yield* Effect.forEach(headers, decodeEntry(bytes, label), { concurrency: 'unbounded' });
    const seen = new Set<string>();
    for (const { width, height } of decoded) {
        const key = `${width}x${height}`;
        if (seen.has(key)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `duplicate ico entry ${key}` }, label)();
        }
        seen.add(key);
    }
    const entries = decoded.map(({ width, height, png }) => ({ width, height, png }));
    return Array.isReadonlyArrayNonEmpty(entries) ? entries : yield* IconographyError.of({ _tag: 'Unreadable', detail: 'empty ico directory' }, label)();
});

const render = Effect.fn('Ico.render')(function* (
    source: Master | Icon,
    options?: {
        readonly sizes?: readonly number[];
        readonly palette?: Palette;
        readonly frame?: (size: number) => typeof Frame.Type;
        readonly dpi?: number;
        readonly subject?: string;
    },
) {
    const renderer = yield* Renderer;
    const subject = labelOf(options?.subject ?? Option.getOrUndefined(Icon.resolve(source).baseDir));
    const requested = options?.sizes ?? DEFAULT_SIZES;
    if (requested.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico requires at least one size' }, subject)();
    }
    const invalidSize = requested.find((size) => Option.isNone(decodeDimension(size)));
    if (invalidSize !== undefined) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico size ${invalidSize} must be an integer in 1..${MAX_DIMENSION}` }, subject)();
    }
    const frames = Array.dedupe(requested).map((size) => options?.frame?.(size) ?? Frame.square(Icon.resolve(source, size), size));
    if (!frames.every(frameWithinLimit)) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico frame exceeds ${MAX_DIMENSION}px` }, subject)();
    }
    const pngs = yield* Effect.forEach(
        frames,
        (frame) =>
            renderer.png(source, {
                ...(options?.palette === undefined ? {} : { palette: options.palette }),
                ...(options?.dpi === undefined ? {} : { dpi: options.dpi }),
                frame,
            }),
        { concurrency: 'unbounded' },
    );
    return yield* encode(pngs, subject);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ico = {
    encode,
    decode,
    render,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ico };
