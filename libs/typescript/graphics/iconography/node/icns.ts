import { Array, Cache, Effect, Option, Predicate, Schema } from 'effect';
import * as IcnsCodec from '#/containers/icns';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import { Renderer } from '#/node/renderer';
import type { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TYPES = ['icp4', 'ic11', 'icp5', 'ic12', 'ic07', 'ic13', 'ic08', 'ic14', 'ic09', 'ic10'] as const;
const isIcnsType = Schema.is(IcnsCodec.Icns.Type);

// --- [OPERATIONS] ----------------------------------------------------------------------

const render = Effect.fn('Icns.render')(function* (source: Master | Icon, options?: { readonly types?: readonly IcnsCodec.Icns['Type'][]; readonly theme?: Theme; readonly frame?: (size: number) => Frame; readonly dpi?: number; readonly subject?: string }) {
    const renderer = yield* Renderer;
    const master = Icon.resolve(source);
    const subject = IconographyError.label('icns', options?.subject, master.sourcePath, master.baseDir);
    const requested = options?.types ?? DEFAULT_TYPES;
    yield* IconographyError.ensure(requested.length > 0, { _tag: 'Unsupported', detail: 'icns requires at least one type' }, subject);
    yield* Option.match(Array.findFirst(requested, Predicate.not(isIcnsType)), { onNone: () => Effect.void, onSome: (invalidType) => IconographyError.of({ _tag: 'Unsupported', detail: `unknown icns type ${IcnsCodec.Icns.formatTag(invalidType)}` }, subject)() });
    const types = Array.dedupe(requested);
    const customFrame = options?.frame;
    const renderOptions = { ...(options?.theme === undefined ? {} : { theme: options.theme }), ...(options?.dpi === undefined ? {} : { dpi: options.dpi }) };
    const renderSize = Effect.fnUntraced(function* (size: number) {
        const frame = customFrame === undefined ? Frame.square(Icon.resolve(source, size), size) : yield* Effect.try({ try: () => customFrame(size), catch: IconographyError.of({ _tag: 'Unsupported', detail: `invalid icns frame for ${size}px` }, subject) });
        const target = Frame.viewport(frame, Icon.resolve(source, Option.getOrUndefined(Frame.targetWidth(frame))).size).size;
        yield* IconographyError.ensure(customFrame === undefined || (Math.round(target.width) === size && Math.round(target.height) === size), { _tag: 'Unsupported', detail: `icns frame does not produce ${size}x${size}` }, subject);
        return yield* renderer.png(source, { ...renderOptions, frame });
    });
    const bySize = yield* Cache.make({ capacity: types.length, lookup: renderSize });
    const pngs = yield* Effect.forEach(types, (type) => Cache.get(bySize, IcnsCodec.Icns.types[type]), { concurrency: 'unbounded' });
    return yield* IcnsCodec.Icns.encode(
        Array.zipWith(types, pngs, (type, png) => ({ type, png })),
        subject,
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icns = { Type: IcnsCodec.Icns.Type, types: IcnsCodec.Icns.types, encode: IcnsCodec.Icns.encode, decode: IcnsCodec.Icns.decode, render } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icns };
