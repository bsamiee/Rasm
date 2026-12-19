import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Icns } from '@rasm/iconography/containers/icns';
import { Ico } from '@rasm/iconography/containers/ico';
import { Icon } from '@rasm/iconography/icon';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Ink } from '@rasm/iconography/rendition/ink';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, FileSystem, Layer, Option, Path, Predicate, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { decode } from 'fast-png';
import { parse } from 'postcss';

// --- [CONSTANTS] -----------------------------------------------------------------------

const schemes = Schema.decodeSync(Theme.Schemes)({ light: { color: '#112233' }, dark: { color: '#ffffff' } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const iconOf = (content: string, attributes = 'viewBox="0 0 24 24"') => Master.parse(`<svg xmlns="http://www.w3.org/2000/svg" ${attributes}>${content}</svg>`).pipe(Effect.map((master) => Icon.of(master)));
const half = iconOf('<rect width="12" height="24" fill="currentColor"/>');

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.mergeAll(layer, Digest.layerWebCrypto, ResvgRenderer.layer.pipe(Layer.provide(layer))))('ResvgRenderer', (suite) => {
    suite.effect.each([
        { content: 'painted ink', svg: '<rect x="4" y="6" width="10" height="8"/>', extent: Option.some(Box.make({ x: 4, y: 6, width: 10, height: 8 })) },
        { content: 'an empty drawing', svg: '', extent: Option.none() },
    ])(
        'measures $content',
        Effect.fnUntraced(function* ({ svg, extent }) {
            assert.deepStrictEqual(yield* (yield* Renderer).measure(yield* iconOf(svg)), extent);
        }),
    );

    suite.effect.each([
        { background: '#ffffff', rects: 2 },
        { background: '#ffffff00', rects: 1 },
    ])(
        'draws $rects rectangles over a background of $background',
        Effect.fnUntraced(function* ({ background, rects }) {
            const frame = yield* Schema.decodeEffect(Frame)({ _tag: 'Contain', width: 32, height: 32, background });
            const root = yield* Master.parseSvgRoot(yield* (yield* Renderer).svg(yield* half, { frame }), 'background');
            assert.lengthOf(
                Master.descendants(root).filter(({ localName }) => localName === 'rect'),
                rects,
            );
        }),
    );

    suite.effect(
        'holds the styles of both schemes in an adaptive SVG',
        Effect.fnUntraced(function* () {
            const root = yield* Master.parseSvgRoot(yield* (yield* Renderer).svg(yield* half, { theme: schemes }), 'adaptive');
            assert.deepStrictEqual(
                Master.descendants(root)
                    .filter(({ localName }) => localName === 'style')
                    .flatMap(({ children }) => parse(children.filter(Predicate.isString).join('')).nodes)
                    .flatMap((rule) => (rule.type === 'rule' ? rule.nodes.filter((node) => node.type === 'decl').map(({ prop, value }) => [rule.selector, prop, value]) : [])),
                [
                    ['svg:root', 'color-scheme', 'light dark'],
                    ['svg', 'color', 'light-dark(rgba(17, 34, 51), rgba(255, 255, 255))'],
                ],
            );
        }),
    );

    suite.effect(
        'bakes one theme into an SVG that renders alone',
        Effect.fnUntraced(function* () {
            const renderer = yield* Renderer;
            const baked = yield* renderer.svg(yield* half, { theme: schemes.light, optimize: true });
            const { data } = yield* renderer.pixels(Icon.of(yield* Master.parse(baked)), { frame: Frame.cases.PixelGrid.make({ width: 2 }) });
            assert.notInclude(baked, '<style');
            assert.notInclude(baked, 'currentColor');
            assert.deepStrictEqual([...data.subarray(0, 8)], [0x11, 0x22, 0x33, 0xff, 0, 0, 0, 0]);
        }),
    );

    suite.effect.each([96, 300])(
        'renders one inch at %d DPI',
        Effect.fnUntraced(function* (dpi) {
            const png = decode(yield* (yield* Renderer).png(yield* iconOf('<rect width="24" height="24" fill="currentColor"/>', 'width="1in" height="1in" viewBox="0 0 24 24"'), { theme: schemes.light, dpi }), { checkCrc: true });
            assert.deepStrictEqual([png.width, png.height, ...png.data.subarray(0, 4)], [dpi, dpi, 0x11, 0x22, 0x33, 0xff]);
        }),
    );

    suite.effect.each([0, -72])(
        'refuses %d DPI',
        Effect.fnUntraced(function* (dpi) {
            const error = yield* Effect.flip((yield* Renderer).png(yield* half, { dpi }));
            assert.deepStrictEqual(error.reason, { _tag: 'Attribute', name: 'dpi', value: `${dpi}` });
        }),
    );

    suite.effect.each([
        { order: 'rgba', pixel: [0x11, 0x22, 0x33, 0xff] },
        { order: 'argb', pixel: [0xff, 0x11, 0x22, 0x33] },
        { order: 'bgra', pixel: [0x33, 0x22, 0x11, 0xff] },
    ] as const)(
        'orders the bytes of each pixel as $order',
        Effect.fnUntraced(function* ({ order, pixel }) {
            const { data } = yield* (yield* Renderer).pixels(yield* half, { theme: schemes.light, frame: Frame.cases.PixelGrid.make({ width: 2 }), order });
            assert.deepStrictEqual([...data], [...pixel, 0, 0, 0, 0, ...pixel, 0, 0, 0, 0]);
        }),
    );

    suite.effect(
        'packs a wide icon into square images of each size',
        Effect.fnUntraced(function* () {
            const renderer = yield* Renderer;
            const wide = yield* iconOf('<rect width="48" height="24"/>', 'viewBox="0 0 48 24"');
            const [favicon, bundle] = yield* Effect.all([renderer.ico(wide, { sizes: [16, 32, 16] }), renderer.icns(wide, { types: ['icp4', 'ic11'] })]);
            const [images, { entries }] = yield* Effect.all([Ico.decode(favicon), Icns.decode(bundle)]);
            assert.deepStrictEqual(
                images.map(({ width, height }) => [width, height]),
                [
                    [16, 16],
                    [32, 32],
                ],
            );
            assert.deepStrictEqual(
                entries.filter(Icns.Entry.guards.Image).map(({ type }) => type),
                ['icp4', 'ic11'],
            );
        }),
    );

    suite.effect(
        'tells fixed colors, the text color, parts, and gradients apart in ink, hidden shapes left out',
        Effect.fnUntraced(function* () {
            const icon = yield* iconOf(
                [
                    '<defs><linearGradient id="g"><stop offset="0" stop-color="#f00"/><stop offset="1" stop-color="#00f"/></linearGradient></defs>',
                    '<rect width="4" height="4" fill="#000000"/>',
                    '<rect width="4" height="4" fill="#000001"/>',
                    '<rect width="4" height="4" fill="currentColor"/>',
                    '<rect width="4" height="4" fill="currentColor" class="accent"/>',
                    '<rect width="4" height="4" fill="url(#g)"/>',
                    '<rect width="4" height="4" fill="currentColor" visibility="hidden"/>',
                ].join(''),
            );
            const { layers } = yield* (yield* Renderer).ink(icon);
            assert.deepStrictEqual(
                layers.map(({ paint }) => Ink.Paint.match(paint, { Fixed: ({ color }) => color.toHex(), Current: () => 'current', Part: ({ name }) => name, Server: ({ kind }) => kind })),
                ['#000000', '#000001', 'current', 'accent', 'linearGradient'],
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

    suite.effect(
        'refuses a font file that does not exist',
        Effect.fnUntraced(function* () {
            const file = (yield* Path.Path).join(yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), 'font.ttf');
            const error = yield* ResvgRenderer.layerWith({ fonts: ResvgRenderer.Fonts.cases.Sources.make({ files: [file] }) }).pipe(Layer.build, Effect.flip);
            assert.deepStrictEqual(error.reason, { _tag: 'Missing', names: [file] });
        }),
    );

    suite.effect(
        'refuses font sources that name no font',
        Effect.fnUntraced(function* () {
            assertInstanceOf(yield* Effect.flip(Schema.decodeEffect(ResvgRenderer.Fonts)({ _tag: 'Sources' })), Schema.SchemaError);
        }),
    );
});
