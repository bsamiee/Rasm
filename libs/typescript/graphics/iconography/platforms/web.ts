import type { Color } from '@rasm/color/color';
import { Array, Effect, Option, Record, Schema, Struct } from 'effect';
import { Mime } from 'effect/http';
import { IconographyError } from '#/errors';
import type { Icon } from '#/icon';
import { Frame } from '#/rendition/frame';
import { Renderer } from '#/rendition/renderer';
import { Theme } from '#/rendition/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MASKABLE_SAFE_ZONE = 2 / 5;

// --- [MODELS] --------------------------------------------------------------------------

const Size = Schema.Int.check(Schema.isGreaterThan(0));
const Sizes = Schema.Struct({ favicon: Schema.NonEmptyArray(Size), touch: Size, any: Schema.NonEmptyArray(Size), maskable: Schema.Array(Size), monochrome: Schema.Array(Size) });
const Purpose = Schema.Literals(['any', 'maskable', 'monochrome']);
const isTheme = Schema.is(Theme);

class WebIcons extends Schema.Class<WebIcons, { readonly brand: unique symbol }>('WebIcons')({
    files: Schema.Record(Schema.String, Schema.Struct({ bytes: Schema.Uint8Array, type: Schema.NonEmptyString })),
    links: Schema.Array(Schema.Struct({ rel: Schema.Literals(['icon', 'apple-touch-icon']), href: Schema.String, type: Schema.Option(Schema.NonEmptyString), sizes: Schema.Option(Schema.NonEmptyString) })),
    manifest: Schema.Array(Schema.Struct({ src: Schema.String, sizes: Schema.NonEmptyString, type: Schema.NonEmptyString, purpose: Purpose })),
}) {
    static readonly build = Effect.fn('WebIcons.build')(function* (
        icon: Icon,
        request: {
            readonly theme: Theme | typeof Theme.Schemes.Type;
            readonly background: Color;
            readonly sizes: typeof Sizes.Encoded;
            readonly base: string;
        },
    ) {
        const renderer = yield* Renderer;
        const sizes = yield* decodeSizes(request.sizes);
        const { theme, background, base } = request;
        const light = isTheme(theme) ? theme : theme.light;
        const fit = Frame.Fit.cases.Snapped.make({});
        const square = (size: number): Frame => Frame.square(icon.select(size), size, fit);
        const file = (name: string) => (bytes: Uint8Array) =>
            Option.orElse(Mime.getType(name), () => (name.endsWith('.ico') ? Option.some('image/x-icon') : Option.none())).pipe(
                Effect.fromOption(IconographyError.from({ _tag: 'Unsupported', format: 'ico', variant: name }, name)),
                Effect.map((type) => ({ name, href: `${base}${name}`, bytes, type })),
            );
        const purposes = {
            any: { stem: 'icon', sizes: sizes.any, frame: square },
            maskable: { stem: 'icon-maskable', sizes: sizes.maskable, frame: (size: number) => Frame.cases.Inscribed.make({ width: size, radius: MASKABLE_SAFE_ZONE, background, fit }) },
            monochrome: { stem: 'icon', sizes: sizes.monochrome, frame: square },
        } as const satisfies Record<typeof Purpose.Type, { readonly stem: string; readonly sizes: readonly number[]; readonly frame: (size: number) => Frame }>;
        const { favicon, vector, touch, manifest } = yield* Effect.all(
            {
                favicon: renderer.ico(icon, { sizes: sizes.favicon, theme: light, frame: square }).pipe(Effect.flatMap(file('favicon.ico'))),
                vector: renderer.svg(icon, { theme, optimize: true }).pipe(
                    Effect.map((svg) => new TextEncoder().encode(svg)),
                    Effect.flatMap(file('icon.svg')),
                ),
                touch: renderer.png(icon, { theme: light, frame: Frame.cases.Contain.make({ width: sizes.touch, height: sizes.touch, background, fit }) }).pipe(Effect.flatMap(file('apple-touch-icon.png'))),
                manifest: Effect.forEach(
                    Record.values(Array.groupBy(Record.collect(purposes, (purpose, row) => row.sizes.map((size) => ({ purpose, size, name: `${row.stem}-${size}.png`, frame: row.frame(size) }))).flat(), Struct.get('name'))),
                    (uses) =>
                        renderer.png(icon, { theme: light, frame: Array.headNonEmpty(uses).frame }).pipe(
                            Effect.flatMap(file(Array.headNonEmpty(uses).name)),
                            Effect.map((rendered) => ({ ...rendered, uses })),
                        ),
                    { concurrency: 'unbounded' },
                ),
            },
            { concurrency: 'unbounded' },
        );
        return WebIcons.make({
            files: Record.fromIterableWith([favicon, vector, touch, ...manifest], ({ name, bytes, type }) => [name, { bytes, type }]),
            links: [
                { rel: 'icon', href: favicon.href, type: Option.none(), sizes: Option.some(dimensions(Array.dedupe(sizes.favicon))) },
                { rel: 'icon', href: vector.href, type: Option.some(vector.type), sizes: Option.some('any') },
                { rel: 'apple-touch-icon', href: touch.href, type: Option.none(), sizes: Option.none() },
            ],
            manifest: manifest.flatMap(({ href, type, uses }) => uses.map(({ purpose, size }) => ({ src: href, sizes: dimensions([size]), type, purpose }))),
        });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const dimensions = (sizes: readonly number[]): string => sizes.map((size) => `${size}x${size}`).join(' ');

const decodeSizes = Schema.decodeEffect(Sizes);

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebIcons };
