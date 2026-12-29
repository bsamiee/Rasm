import type { Color } from '@rasm/color/color';
import { Array, Effect, Equal, Record, Schema, Struct } from 'effect';
import { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Ico } from '#/formats/ico';
import { Frame } from '#/rendering/frame';
import { Renderer } from '#/rendering/renderer';
import type { IconTheme } from '#/rendering/theme';

// --- [VALUES] --------------------------------------------------------------------------

const PURPOSES = { any: 'icon', monochrome: 'icon', maskable: 'icon-maskable' } as const;
const SIZES = { favicon: [48], touch: 180, any: [64, 192, 512], maskable: [512], monochrome: [512] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Pixels = Frame.cases.Square.fields.width;
const Sizes = Schema.Struct({ favicon: Schema.NonEmptyArray(Schema.Int), touch: Pixels, ...Struct.Record(Struct.keys(PURPOSES), Schema.Array(Pixels)) });

type Frames = Readonly<Record<keyof typeof Sizes.Type, (size: number) => Frame>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const webIcons = Effect.fn('webIcons')(function* (icon: IconFamily, { theme, background, sizes: sizeOverrides, base = '/', frames }: { readonly theme: IconTheme; readonly background: Color; readonly sizes?: Partial<typeof Sizes.Type>; readonly base?: string; readonly frames?: Partial<Frames> }) {
    const renderer = yield* Renderer;
    const sizes = yield* Effect.mapError(decodeSizes({ ...SIZES, ...sizeOverrides }), IconographyError.from({ _tag: 'Attribute', name: 'sizes' }, icon.select().subject));
    const snap = { minimumStemWidth: 1 };
    const squareFrame = (width: number) => Frame.cases.Square.make({ width, snap });
    const frameFor: Frames = { favicon: squareFrame, any: squareFrame, monochrome: squareFrame, touch: (width) => Frame.cases.Contain.make({ width, height: width, background, snap }), maskable: (width) => Frame.cases.Inscribed.make({ width, radius: 2 / 5, background, snap }), ...frames };
    const folder = base.endsWith('/') ? base : `${base}/`;
    const file = (name: string, type: string, bytes: Uint8Array) => ({ name, href: `${folder}${name}`, type, bytes });
    const uses = Struct.keys(PURPOSES).flatMap((purpose) => Array.dedupe(sizes[purpose]).map((size) => ({ purpose, size, frame: frameFor[purpose](size) })));
    const groups = Array.groupBy(uses, ({ purpose, size }) => `${PURPOSES[purpose]}-${size}.png`);
    const { favicon, vector, touch, images } = yield* Effect.all(
        {
            favicon: Effect.map(Ico.render(icon, { theme, sizes: sizes.favicon, frame: frameFor.favicon }), (ico) => file('favicon.ico', 'image/x-icon', ico.encode())),
            vector: renderer.svg(icon, { theme }).pipe(
                Effect.flatMap((master) => Effect.fromResult(master.optimize({ plugins: ['cleanupIds', 'removeUnknownsAndDefaults'] }))),
                Effect.map(({ source }) => file('icon.svg', 'image/svg+xml', new TextEncoder().encode(source))),
            ),
            touch: Effect.map(renderer.png(icon, { theme, frame: frameFor.touch(sizes.touch) }), (png) => file('apple-touch-icon.png', 'image/png', png)),
            images: Effect.forEach(
                Record.toEntries(groups).flatMap(([name, group]) =>
                    Array.groupWith(group, (a, b) => Equal.equals(a.frame, b.frame)).map((fileUses, index) => {
                        const { frame, purpose, size } = Array.headNonEmpty(fileUses);
                        return { name: index === 0 ? name : `icon-${purpose}-${size}.png`, frame, fileUses };
                    }),
                ),
                ({ name, frame, fileUses }) => Effect.map(renderer.png(icon, { theme, frame }), (png) => ({ ...file(name, 'image/png', png), fileUses })),
                { concurrency: 'unbounded' },
            ),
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
        manifestIcons: images.flatMap(({ href, type, fileUses }) => fileUses.map(({ purpose, size }) => ({ src: href, sizes: dimensions(size), type, purpose }))),
    };
});

const decodeSizes = Schema.decodeEffect(Sizes);

const dimensions = (size: number): string => `${size}x${size}`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { webIcons };
