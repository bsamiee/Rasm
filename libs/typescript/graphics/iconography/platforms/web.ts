import type { Color } from '@rasm/color/color';
import { Array, Effect, pipe, Record, Struct } from 'effect';
import { Ico } from '#/containers/ico';
import type { IconFamily } from '#/family';
import { Frame } from '#/rendering/frame';
import { Renderer } from '#/rendering/renderer';
import type { IconTheme } from '#/rendering/theme';

// --- [VALUES] --------------------------------------------------------------------------

const MASKABLE_SAFE_ZONE = 2 / 5;
const PURPOSES = { any: 'icon', monochrome: 'icon', maskable: 'icon-maskable' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Frames = Readonly<Record<'favicon' | 'touch' | keyof typeof PURPOSES, (size: number) => Frame>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const webIcons = Effect.fn('webIcons')(function* (
    icon: IconFamily,
    {
        theme,
        dark,
        background,
        sizes,
        base = '/',
        frames,
    }: { readonly theme: IconTheme; readonly dark?: IconTheme; readonly background: Color; readonly sizes: { readonly favicon: Array.NonEmptyReadonlyArray<number>; readonly touch: number } & Readonly<Record<keyof typeof PURPOSES, readonly number[]>>; readonly base?: string; readonly frames?: Partial<Frames> },
) {
    const renderer = yield* Renderer;
    const snap = { minimum: 1 };
    const onGrid = (width: number) => Frame.cases.PixelGrid.make({ width, snap });
    const framed: Frames = { favicon: onGrid, any: onGrid, monochrome: onGrid, touch: (size) => Frame.cases.Contain.make({ width: size, height: size, background, snap }), maskable: (width) => Frame.cases.Inscribed.make({ width, radius: MASKABLE_SAFE_ZONE, background, snap }), ...frames };
    const file = (name: string, type: string, bytes: Uint8Array) => ({ name, href: `${base}${name}`, type, bytes });
    const uses = Struct.keys(PURPOSES).flatMap((purpose) => sizes[purpose].map((size) => ({ purpose, size, name: `${PURPOSES[purpose]}-${size}.png` })));
    const { favicon, vector, touch, images } = yield* Effect.all(
        {
            favicon: Effect.map(Ico.render(icon, { theme, sizes: sizes.favicon, frame: framed.favicon }), (ico) => file('favicon.ico', 'image/x-icon', ico.encode())),
            vector: renderer.svg(icon, { theme, ...(dark !== undefined && { dark }) }).pipe(
                Effect.flatMap((master) => master.optimize()),
                Effect.map(({ source }) => file('icon.svg', 'image/svg+xml', new TextEncoder().encode(source))),
            ),
            touch: Effect.map(renderer.png(icon, { theme, frame: framed.touch(sizes.touch) }), (png) => file('apple-touch-icon.png', 'image/png', png)),
            images: Effect.forEach(Record.values(Array.groupBy(uses, Struct.get('name'))), (shared) => pipe(Array.headNonEmpty(shared), ({ name, purpose, size }) => Effect.map(renderer.png(icon, { theme, frame: framed[purpose](size) }), (png) => ({ ...file(name, 'image/png', png), shared }))), {
                concurrency: 'unbounded',
            }),
        },
        { concurrency: 'unbounded' },
    );
    return {
        files: Record.fromIterableWith([favicon, vector, touch, ...images], ({ name, bytes, type }) => [name, { bytes, type }]),
        links: [
            { rel: 'icon', href: favicon.href, sizes: Array.dedupe(sizes.favicon).map(dimensions).join(' ') },
            { rel: 'icon', href: vector.href, type: vector.type, sizes: 'any' },
            { rel: 'apple-touch-icon', href: touch.href },
        ],
        manifest: images.flatMap(({ href, type, shared }) => shared.map(({ purpose, size }) => ({ src: href, sizes: dimensions(size), type, purpose }))),
    };
});

const dimensions = (size: number): string => `${size}x${size}`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { webIcons };
