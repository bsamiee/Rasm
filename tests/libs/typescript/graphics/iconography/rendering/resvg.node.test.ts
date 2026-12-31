import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { IconFamily } from '@rasm/iconography/family';
import { Icns } from '@rasm/iconography/formats/icns';
import { Ico } from '@rasm/iconography/formats/ico';
import { Frame } from '@rasm/iconography/rendering/frame';
import { Ink } from '@rasm/iconography/rendering/ink';
import { Renderer } from '@rasm/iconography/rendering/renderer';
import { Resvg } from '@rasm/iconography/rendering/resvg.node';
import { IconTheme } from '@rasm/iconography/rendering/theme';
import { sampleFont } from '@rasm/testing/sample-font';
import { Array, Effect, FileSystem, Layer, Number, Option, Path, Schema, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { decode } from 'fast-png';
import { parse } from 'postcss';

// --- [FIXTURES] ------------------------------------------------------------------------

const CLEAR = [0, 0, 0, 0];
const INK = [0x11, 0x22, 0x33, 0xff];
const P3_RED = Color.of(Color.gamuts.P3.space, [1, 0, 0]);
const PICTURE = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==';
const ROUNDINGS = 6;
const WHITE = [0xff, 0xff, 0xff, 0xff];

const Offset = Schema.Int.check(Schema.isBetween({ minimum: -100, maximum: 100 }));
const Side = Schema.Int.check(Schema.isBetween({ minimum: 4, maximum: 400 }));

const adaptive = Schema.decodeSync(IconTheme)({ color: { light: '#112233', dark: '#ffffff' } });
const theme = Schema.decodeSync(IconTheme)({ color: '#112233' });

const iconOf = (content: string, attributes = 'viewBox="0 0 24 24"') => Effect.fromResult(IconFamily.parse(`<svg xmlns="http://www.w3.org/2000/svg" ${attributes}>${content}</svg>`));

const half = iconOf('<rect width="12" height="24" fill="currentColor"/>');

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.provideMerge(Resvg.layer(), layer))('Resvg', (suite) => {
    // --- [MEASUREMENT]

    suite.effect.prop(
        'measures a drawing in units of its viewBox, at any size and alignment it states',
        { x: Offset, y: Offset, width: Side, height: Side, scale: Side, alignment: Schema.Literals(['none', 'xMinYMax meet', 'xMidYMid slice']) },
        Effect.fnUntraced(function* ({ x, y, width, height, scale, alignment }) {
            const icon = yield* iconOf(`<rect x="${x + width / 4}" y="${y}" width="${width / 2}" height="${height / 4}"/>`, `viewBox="${x} ${y} ${width} ${height}" width="${scale}" height="24" preserveAspectRatio="${alignment}"`);
            const bounds = yield* Effect.flatMap((yield* Renderer).measure(icon), Effect.fromOption);
            const expected = { x: x + width / 4, y, width: width / 2, height: height / 4 };
            const { roundoff } = yield* (yield* Renderer).ink(icon);
            const slack = ROUNDINGS * roundoff * Math.max(1, width / scale, height / 24);
            Struct.keys(expected).forEach((key) => assert.approximately(bounds[key], expected[key], slack, key));
        }),
    );

    suite.effect(
        'balances a picture beside a shape by the box of each',
        Effect.fnUntraced(function* () {
            const ink = yield* (yield* Renderer).ink(yield* iconOf(`<image x="2" y="4" width="8" height="8" preserveAspectRatio="none" href="${PICTURE}"/><rect x="14" y="4" width="8" height="8"/>`));
            const { bounds, centroid } = Option.getOrThrow(ink.metrics());
            assert.deepStrictEqual(
                [Struct.pick(bounds, ['x', 'y', 'width', 'height']), centroid],
                [
                    { x: 2, y: 4, width: 20, height: 8 },
                    { x: 12, y: 8 },
                ],
            );
        }),
    );

    suite.effect(
        'measures nothing in an empty drawing',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* (yield* Renderer).measure(yield* iconOf('')), Option.none());
        }),
    );

    // --- [RENDERING]

    suite.effect.each([
        { drawing: 'light where a theme of two modes is asked for none', rendition: { theme: adaptive }, background: undefined, pixels: [INK, CLEAR] },
        { drawing: 'in the mode asked for', rendition: { theme: adaptive, mode: 'dark' }, background: undefined, pixels: [WHITE, CLEAR] },
        { drawing: 'over its background', rendition: { theme }, background: '#ffffff', pixels: [INK, WHITE] },
        { drawing: 'alone where its background is clear', rendition: { theme }, background: '#ffffff00', pixels: [INK, CLEAR] },
    ] as const)(
        'draws a mark on the left half $drawing',
        Effect.fnUntraced(function* ({ rendition, background, pixels }) {
            const frame = yield* Schema.decodeEffect(Frame)({ _tag: 'PixelGrid', width: 2, ...(background !== undefined && { background }) });
            const { data } = yield* (yield* Renderer).bitmap(yield* half, { ...rendition, frame });
            assert.deepStrictEqual([...data], [...pixels, ...pixels].flat());
        }),
    );

    suite.effect.each([
        { colors: 'of two modes', drawing: adaptive, mode: undefined, rules: ['svg:root{color-scheme:light dark}', 'svg{color:light-dark(rgba(17, 34, 51), rgba(255, 255, 255))}'] },
        { colors: 'beyond sRGB in one mode', drawing: IconTheme.of(P3_RED), mode: undefined, rules: ['@media (color-gamut:p3){svg{color:color(display-p3 1 0 0)}}'] },
        { colors: 'beyond sRGB in the mode asked for', drawing: IconTheme.of(AdaptiveColor.of(Color.white, P3_RED)), mode: 'dark', rules: ['@media (color-gamut:p3){svg{color:color(display-p3 1 0 0)}}'] },
    ] as const)(
        'keeps colors $colors in the styles of an SVG',
        Effect.fnUntraced(function* ({ drawing, mode, rules }) {
            const master = yield* (yield* Renderer).svg(yield* half, { theme: drawing, ...(mode !== undefined && { mode }) });
            const styles = master.elements().filter(({ localName }) => localName === 'style');
            assert.includeMembers(
                styles.flatMap((element) => parse(Xml.text(element)).nodes.map(String)),
                [...rules],
            );
        }),
    );

    suite.effect(
        'bakes one theme into an SVG that renders alone',
        Effect.fnUntraced(function* () {
            const renderer = yield* Renderer;
            const master = yield* renderer.svg(yield* half, { theme });
            const { data } = yield* renderer.bitmap(IconFamily.of(master), { frame: Frame.cases.PixelGrid.make({ width: 2 }) });
            assert.notInclude(master.source, '<style');
            assert.notInclude(master.source, 'currentColor');
            assert.deepStrictEqual([...data.subarray(0, 8)], [0x11, 0x22, 0x33, 0xff, 0, 0, 0, 0]);
        }),
    );

    suite.effect.each([
        { art: 'as drawn', snap: undefined },
        { art: 'fitted to the pixel grid', snap: { minimumStemWidth: 1 } },
    ])(
        'fades strokes that cross as one drawing over a full background, $art',
        Effect.fnUntraced(function* ({ snap }) {
            const cross = yield* iconOf('<path d="M4 12H20M12 4V20" stroke="currentColor" stroke-width="4"/><path d="M4 12H20" stroke="currentColor" stroke-width="4"/>');
            const bitmapOver = (background?: Color) => Renderer.use((renderer) => renderer.bitmap(cross, { theme, opacity: 0.65, frame: Frame.cases.PixelGrid.make({ width: 48, ...(snap !== undefined && { snap }), ...(background !== undefined && { background }) }) }));
            const [clear, full] = yield* Effect.all([bitmapOver(), bitmapOver(Color.white)]);
            const alphasOf = (data: Iterable<number>) => Array.fromIterable(data).filter((_, index) => index % 4 === 3);
            assert.approximately(Number.ReducerMax.combineAll(alphasOf(clear.data)), 0.65 * 0xff, 1);
            assert.deepStrictEqual(Array.dedupe(alphasOf(full.data)), [0xff]);
        }),
    );

    suite.effect.each([
        { drawing: 'a gradient', content: '<defs><linearGradient id="g"><stop stop-color="#f00"/><stop offset="1" stop-color="#00f"/></linearGradient></defs><rect width="24" height="24" fill="url(#g)"/>' },
        { drawing: 'a pattern', content: '<defs><pattern id="g" width="4" height="4" patternUnits="userSpaceOnUse"><rect width="2" height="4" fill="#f00"/></pattern></defs><rect width="24" height="24" fill="url(#g)"/>' },
        { drawing: 'a picture', content: `<image width="24" height="24" href="${PICTURE}"/>` },
        { drawing: 'a blend of two shapes', content: '<rect width="24" height="24" fill="#0f0"/><rect width="12" height="24" fill="#f00" style="mix-blend-mode:screen"/>' },
        { drawing: 'a mask', content: '<defs><mask id="m"><rect width="12" height="24" fill="#fff"/></mask></defs><rect width="24" height="24" mask="url(#m)"/>' },
        { drawing: 'a faded group of shapes that overlap', content: '<g opacity=".5"><rect width="16" height="24" fill="#f00"/><rect x="8" width="16" height="24" fill="#f00"/></g>' },
        { drawing: 'a faded group of shapes side by side', content: '<g opacity=".5"><rect width="12" height="24" fill="#f00"/><rect x="12" width="12" height="24" fill="#00f"/></g>' },
        { drawing: 'a faded shape with a stroke over its fill', content: '<rect x="4" y="4" width="16" height="16" stroke="#00f" stroke-width="4" opacity=".5"/>' },
        { drawing: 'a part over a color of its own', content: '<rect class="accent" width="12" height="24" fill="#339af0"/><g fill="#339af0"><rect class="accent" x="12" width="12" height="24"/></g>' },
        { drawing: 'a part that holds a shape in the text color', content: '<g class="accent"><rect width="24" height="24" fill="currentColor"/></g>' },
        { drawing: 'a part that fills a line and strokes a shape', content: '<path class="accent" d="M4 4V20H20" stroke="#0f0" stroke-width="2"/><rect class="line" x="4" y="4" width="8" height="8" fill="none" stroke-width="2"/>' },
        { drawing: 'two parts on one shape', content: '<rect class="accent faint" width="24" height="24" fill="currentColor"/>' },
    ])(
        'draws $drawing alike with and without a fit to pixels its edges lie on',
        Effect.fnUntraced(function* ({ content }) {
            const renderer = yield* Renderer;
            const icon = yield* iconOf(content);
            const parts = yield* Schema.decodeEffect(IconTheme)({ color: { light: '#112233', dark: '#ffffff' }, parts: { accent: { fill: { light: '#ff0000', dark: '#ffff00' } }, line: { stroke: '#00ff0080' }, faint: { opacity: 0.5 } } });
            const pixelsOf = Effect.fnUntraced(function* (mode: 'light' | 'dark', snap: { readonly minimumStemWidth: number } | undefined) {
                const rendition = { theme: parts, mode, frame: Frame.cases.PixelGrid.make({ width: 24, ...(snap !== undefined && { snap }) }) };
                const master = yield* renderer.svg(icon, rendition);
                const bitmaps = yield* Effect.all([renderer.bitmap(icon, rendition), renderer.bitmap(IconFamily.of(master))]);
                return bitmaps.map(({ data }) => Uint8Array.from(data).toHex());
            });
            const [light, dark] = yield* Effect.all([pixelsOf('light', undefined), pixelsOf('dark', undefined)]);
            assert.deepStrictEqual(yield* Effect.all([pixelsOf('light', { minimumStemWidth: 1 }), pixelsOf('dark', { minimumStemWidth: 1 })]), [light, dark]);
        }),
    );

    suite.effect(
        'follows the page in the color of a part, fitted to pixels or not',
        Effect.fnUntraced(function* () {
            const parts = yield* Schema.decodeEffect(IconTheme)({ color: '#112233', parts: { accent: { fill: { light: '#ff0000', dark: '#ffff00' } } } });
            const master = yield* (yield* Renderer).svg(yield* iconOf('<rect class="accent" width="24" height="24" fill="#339af0"/>'), { theme: parts, frame: Frame.cases.PixelGrid.make({ width: 24, snap: { minimumStemWidth: 1 } }) });
            const shape = master.elements().find(({ localName }) => localName === 'path');
            const style = master.elements().find(({ localName }) => localName === 'style');
            assert.include(style === undefined ? '' : Xml.text(style), `.${shape?.attributes['class']}{color:light-dark(rgba(255, 0, 0), rgba(255, 255, 0))}`);
        }),
    );

    suite.effect.each([96, 300])(
        'renders one inch at %d DPI, and states that resolution',
        Effect.fnUntraced(function* (dpi) {
            const png = decode(yield* (yield* Renderer).png(yield* iconOf('<rect width="24" height="24" fill="currentColor"/>', 'width="1in" height="1in" viewBox="0 0 24 24"'), { theme, dpi }), { checkCrc: true });
            assert.deepStrictEqual([png.width, png.height, png.resolution, ...png.data.subarray(0, 4)], [dpi, dpi, { x: Math.round(dpi / 0.0254), y: Math.round(dpi / 0.0254), unit: 1 }, ...INK]);
        }),
    );

    suite.effect(
        'packs a wide icon into square images of each size',
        Effect.fnUntraced(function* () {
            const wide = yield* iconOf('<rect width="48" height="24"/>', 'viewBox="0 0 48 24"');
            const [favicon, bundle] = yield* Effect.all([Ico.render(wide, { sizes: [16, 32, 16] }), Icns.render(wide, { types: ['icp4', 'ic11'] })]);
            assert.deepStrictEqual(
                favicon.images.map(({ width, height }) => [width, height]),
                [
                    [16, 16],
                    [32, 32],
                ],
            );
            assert.deepStrictEqual(Struct.keys(bundle.images()), ['icp4', 'ic11']);
        }),
    );

    suite.effect.each([-72, 0])(
        'names a rendition of %d DPI in place of ignoring it',
        Effect.fnUntraced(function* (dpi) {
            const error = yield* Effect.flip((yield* Renderer).png(yield* half, { dpi }));
            assert.deepStrictEqual(error.reason, { _tag: 'Attribute', name: 'rendition' });
        }),
    );

    suite.effect(
        'refuses an image of more pixels than its layer allows',
        Effect.fnUntraced(function* () {
            const icon = yield* half;
            const renderAt = (width: number) => Renderer.use((renderer) => renderer.png(icon, { frame: Frame.cases.PixelGrid.make({ width }) })).pipe(Effect.provide(Resvg.layer({ maxPixels: 32 * 32 })));
            assert.strictEqual(decode(yield* renderAt(32)).width, 32);
            assert.strictEqual((yield* Effect.flip(renderAt(33))).reason._tag, 'Render');
        }),
    );

    // --- [INK]

    suite.effect(
        'tells fixed colors, the text color, parts, and gradients apart in ink, hidden shapes left out',
        Effect.fnUntraced(function* () {
            const icon = yield* iconOf(
                [
                    '<defs><linearGradient id="g"><stop offset="0" stop-color="#f00"/><stop offset="1" stop-color="#00f"/></linearGradient></defs>',
                    '<rect width="4" height="4" fill="#000000"/>',
                    '<rect width="4" height="4" fill="#000001"/>',
                    '<rect width="4" height="4" fill="#000080"/>',
                    '<rect width="4" height="4" fill="#010080"/>',
                    '<rect width="4" height="4" fill="currentColor"/>',
                    '<rect width="4" height="4" fill="currentColor" class="accent"/>',
                    '<rect width="4" height="4" fill="url(#g)"/>',
                    '<rect width="4" height="4" fill="currentColor" visibility="hidden"/>',
                ].join(''),
            );
            const { layers } = yield* (yield* Renderer).ink(icon);
            assert.deepStrictEqual(
                layers.map(({ paint }) => Ink.Paint.match(paint, { Fixed: ({ color }) => color.toHex(), Current: () => 'current', Part: ({ name }) => name, Server: ({ kind }) => kind })),
                ['#000000', '#000001', '#000080', '#010080', 'current', 'accent', 'linearGradient'],
            );
        }),
    );

    suite.effect.each([
        { content: 'a stroke scaled evenly as a stroke of the scaled width', svg: '<path d="M2 2H10" transform="scale(2)" fill="none" stroke="currentColor"/>', tags: ['Stroke'], area: 16 * 2 },
        { content: 'a stroke scaled unevenly as its outline', svg: '<path d="M2 4H10" transform="scale(2 1)" fill="none" stroke="currentColor" stroke-width="2"/>', tags: ['Fill'], area: 16 * 2 },
        { content: 'a clipped shape as the part inside its clip', svg: '<defs><clipPath id="c"><rect width="10" height="10"/></clipPath></defs><rect width="24" height="24" fill="currentColor" clip-path="url(#c)"/>', tags: ['Fill'], area: 10 * 10 },
        { content: 'a stroke painted under its fill first', svg: '<rect x="4" y="4" width="16" height="16" fill="currentColor" stroke="#f00" stroke-width="2" paint-order="stroke"/>', tags: ['Stroke', 'Fill'], area: 18 * 18 },
    ])(
        'reads $content',
        Effect.fnUntraced(function* ({ svg, tags, area }) {
            const ink = yield* (yield* Renderer).ink(yield* iconOf(svg));
            assert.deepStrictEqual(
                ink.layers.map(({ _tag }) => _tag),
                tags,
            );
            assert.closeTo(ink.outline().area(), area, 1e-3);
        }),
    );

    suite.effect.each([
        { variant: 'mask', svg: '<defs><mask id="m"><rect width="24" height="24" fill="#fff"/></mask></defs><rect width="24" height="24" mask="url(#m)"/>' },
        { variant: 'filter', svg: '<defs><filter id="f"><feGaussianBlur stdDeviation="1"/></filter></defs><rect width="24" height="24" filter="url(#f)"/>' },
    ])(
        'refuses to read ink through a $variant',
        Effect.fnUntraced(function* ({ variant, svg }) {
            const error = yield* Effect.flip((yield* Renderer).ink(yield* iconOf(svg)));
            assert.deepStrictEqual(error.reason, { _tag: 'Unsupported', format: 'svg', variant });
        }),
    );

    suite.effect.each(['bytes', 'a file', 'a folder'])(
        'draws text from a font given as %s, and names the family it lacks without one',
        Effect.fnUntraced(function* (source) {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const file = path.join(folder, 'probe.otf');
            yield* fs.writeFile(file, sampleFont({}));
            const fonts = { bytes: sampleFont({}), 'a file': file, 'a folder': { folder } }[source] ?? file;
            const icon = yield* iconOf('<text x="2" y="20" font-family="Sample" font-size="20">A</text>');
            const inkOf = Renderer.use((renderer) => renderer.ink(icon));
            const ink = yield* Effect.provide(inkOf, Resvg.layer({ fonts: [fonts] }));
            const bounds = Option.getOrThrow(ink.outline().bounds());
            const expected = { x: 2, y: 6, width: 10, height: 14 };
            Struct.keys(expected).forEach((key) => assert.approximately(bounds[key], expected[key], ROUNDINGS * ink.roundoff, key));
            assert.deepStrictEqual(
                ink.layers.map(({ _tag }) => _tag),
                ['Text'],
            );
            assert.deepStrictEqual((yield* Effect.flip(inkOf)).reason, { _tag: 'Missing', names: ['Sample'] });
        }),
    );
});
