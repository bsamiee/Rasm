import { layerPosix } from '@effect/platform-node/NodePath';
import { assert, layer } from '@effect/vitest';
import { assertFailure, assertSuccess } from '@effect/vitest/utils';
import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { IconComposer } from '@rasm/iconography/containers/icon-composer';
import { IconFamily } from '@rasm/iconography/family';
import { Renderer } from '@rasm/iconography/rendering/renderer';
import { Resvg } from '@rasm/iconography/rendering/resvg.node';
import { IconTheme } from '@rasm/iconography/rendering/theme';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Layer, Option, Record, Result, Schema, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const iconOf = (content: string) => Effect.fromResult(IconFamily.parse(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">${content}</svg>`));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.provide(Resvg.layer(), layerPosix), { excludeTestServices: true })('IconComposer', (it) => {
    it.effect(
        'writes one layer per color, front first, with dark fills and ink centered by its centroid',
        Effect.fnUntraced(function* () {
            const icon = yield* iconOf('<g fill="currentColor"><path d="M2 2H12V22H2Z"/><path class="accent" d="M12 2H16V22H12Z"/></g>');
            const theme = yield* Schema.decodeEffect(IconTheme)({ color: { light: '#000000', dark: '#ffffff' }, parts: { accent: { fill: { light: '#0000ff', dark: '#00ff00' } } } });
            const bundle = yield* IconComposer.create(icon, { extent: 48, stroke: 1, theme, background: AdaptiveColor.of(Color.black) });
            const files = bundle.files();
            assert.deepStrictEqual(Record.keys(files).toSorted(), ['Assets/mark 1.svg', 'Assets/mark 2.svg', 'icon.json']);
            const position = { scale: 2, 'translation-in-points': [(12 - 9) * 2, 0] };
            assert.deepStrictEqual(yield* Schema.decodeEffect(Schema.fromJsonString(Schema.Unknown))(new TextDecoder().decode(files['icon.json'])), {
                fill: { solid: 'srgb:0,0,0,1' },
                groups: [
                    {
                        layers: [
                            { name: 'mark 2', 'image-name': 'mark 2.svg', position, fill: { solid: 'srgb:0,0,1,1' }, 'fill-specializations': [{ appearance: 'dark', value: { solid: 'srgb:0,1,0,1' } }] },
                            { name: 'mark 1', 'image-name': 'mark 1.svg', position, fill: { solid: 'srgb:0,0,0,1' }, 'fill-specializations': [{ appearance: 'dark', value: { solid: 'srgb:1,1,1,1' } }] },
                        ],
                    },
                ],
            });
            assertSuccess(IconComposer.decode(files), bundle);
        }),
    );

    it.effect(
        'draws strokes at the stated share of the canvas',
        Effect.fnUntraced(function* () {
            const { assets } = yield* IconComposer.create(yield* iconOf('<path d="M4 12H20" fill="none" stroke="currentColor" stroke-width="2"/>'), { extent: 512, stroke: 1 / 8 });
            const asset = yield* Effect.fromResult(IconFamily.parse(Option.getOrThrow(Record.get(assets, 'mark.svg'))));
            assert.deepStrictEqual(yield* (yield* Renderer).measure(asset), Option.some(Box.make({ x: 4, y: 10.5, width: 16, height: 3 })));
        }),
    );

    it.each([
        { read: 'srgb:0.25,0.5,0.75,0.8', written: 'srgb:0.25,0.5,0.75,0.8' },
        { read: 'display-p3:1,0,0,1', written: 'display-p3:1,0,0,1' },
        { read: 'extended-srgb:1.5,-0.2,0,1', written: 'extended-srgb:1.5,-0.2,0,1' },
        { read: 'gray:0.5,0.75', written: 'srgb:0.5,0.5,0.5,0.75' },
        { read: 'extended-gray:1.2,1', written: 'extended-srgb:1.2,1.2,1.2,1' },
    ] as const)('reads the color $read and writes $written, the narrowest space that holds it', ({ read, written }) => {
        assert.strictEqual(Schema.encodeSync(IconComposer.Color)(Schema.decodeSync(IconComposer.Color)(read)), written);
    });

    it('writes each missing component of a color as zero', () => {
        assert.strictEqual(Schema.encodeSync(IconComposer.Color)(Color.of(Color.gamuts.sRGB.space, [null, 1, null], null)), 'srgb:0,1,0,0');
    });

    it.effect.each([
        { fault: 'an extent nobody sees', content: '<path d="M4 12H20"/>', weights: { extent: 0, stroke: 0.08 }, reason: { _tag: 'Attribute', name: 'options' } },
        { fault: 'strokes of two widths', content: '<g fill="none" stroke="currentColor"><path d="M2 6h20" stroke-width="1"/><path d="M2 18h20" stroke-width="3"/></g>', weights: { extent: 512, stroke: 0.08 }, reason: { _tag: 'Conflict', key: 'stroke-width' } },
        {
            fault: 'a gradient',
            content: '<defs><linearGradient id="g"><stop offset="0" stop-color="#f00"/><stop offset="1" stop-color="#00f"/></linearGradient></defs><rect width="24" height="24" fill="url(#g)"/>',
            weights: { extent: 512, stroke: 0.08 },
            reason: { _tag: 'Unsupported', format: 'icon', variant: 'linearGradient' },
        },
    ] as const)(
        'refuses to build an icon of $fault',
        Effect.fnUntraced(function* ({ content, weights, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(IconComposer.create(yield* iconOf(content), weights))).reason, reason);
        }),
    );

    it.each([
        { fault: 'no document', files: {}, reason: { _tag: 'Missing', names: ['icon.json'] } },
        { fault: 'a document that is not JSON', files: { 'icon.json': new TextEncoder().encode('{broken') }, reason: { _tag: 'Malformed', format: 'icon' } },
        { fault: 'a layer whose image is absent', files: { 'icon.json': new TextEncoder().encode('{"groups":[{"layers":[{"image-name":"mark.svg"}]}]}') }, reason: { _tag: 'Missing', names: ['mark.svg'] } },
    ] as const)('refuses to read a bundle with $fault', ({ files, reason }) => {
        assertFailure(Result.mapError(IconComposer.decode(files), Struct.get('reason')), reason);
    });
});
