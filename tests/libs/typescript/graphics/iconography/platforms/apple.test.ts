import { layerPosix } from '@effect/platform-node/NodePath';
import { assert, layer } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Icon } from '@rasm/iconography/icon';
import { IconComposer } from '@rasm/iconography/platforms/apple';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Layer, Option, Record, Schema } from 'effect';
import { Digest } from 'effect/crypto';

// --- [OPERATIONS] ----------------------------------------------------------------------

const iconOf = (content: string) => Master.parse(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">${content}</svg>`).pipe(Effect.map((master) => Icon.of(master)));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(layerPosix)), Digest.layerWebCrypto), { excludeTestServices: true })('IconComposer', (it) => {
    it.effect(
        'writes one layer per tone, front first, with dark fills and ink centered by its centroid',
        Effect.fnUntraced(function* () {
            const icon = yield* iconOf('<g fill="currentColor"><path d="M2 2H12V22H2Z"/><path class="accent" d="M12 2H16V22H12Z"/></g>');
            const theme = yield* Schema.decodeEffect(Theme.Schemes)({ light: { color: '#000000', parts: { accent: { fill: '#0000ff' } } }, dark: { color: '#ffffff', parts: { accent: { fill: '#00ff00' } } } });
            const bundle = yield* IconComposer.build(icon, { extent: 48, stroke: 1, theme, background: theme.light.color });
            const files = yield* bundle.files();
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
            assert.deepStrictEqual(yield* IconComposer.decode(files), bundle);
        }),
    );

    it.effect(
        'draws strokes at the stated share of the canvas',
        Effect.fnUntraced(function* () {
            const { assets } = yield* IconComposer.build(yield* iconOf('<path d="M4 12H20" fill="none" stroke="currentColor" stroke-width="2"/>'), { extent: 512, stroke: 1 / 8 });
            const asset = Icon.of(yield* Master.parse(Option.getOrThrow(Record.get(assets, 'mark.svg'))));
            assert.deepStrictEqual(yield* (yield* Renderer).measure(asset), Option.some(Box.make({ x: 4, y: 10.5, width: 16, height: 3 })));
        }),
    );

    it.effect.each([
        { read: 'srgb:0.25,0.5,0.75,0.8', written: 'srgb:0.25,0.5,0.75,0.8' },
        { read: 'display-p3:1,0,0,1', written: 'display-p3:1,0,0,1' },
        { read: 'extended-srgb:1.5,-0.2,0,1', written: 'extended-srgb:1.5,-0.2,0,1' },
        { read: 'gray:0.5,0.75', written: 'srgb:0.5,0.5,0.5,0.75' },
        { read: 'extended-gray:1.2,1', written: 'extended-srgb:1.2,1.2,1.2,1' },
    ] as const)(
        'reads the color $read and writes $written, the narrowest space that holds it',
        Effect.fnUntraced(function* ({ read, written }) {
            assert.strictEqual(yield* Schema.encodeEffect(IconComposer.Color)(yield* Schema.decodeEffect(IconComposer.Color)(read)), written);
        }),
    );

    it.effect(
        'refuses a color whose alpha passes 1',
        Effect.fnUntraced(function* () {
            assertInstanceOf(yield* Effect.flip(Schema.decodeEffect(IconComposer.Color)('srgb:0.5,0.5,0.5,1.2')), Schema.SchemaError);
        }),
    );

    it.effect.each([
        { fault: 'no extent', content: '<rect width="24" height="24"/>', weights: { extent: 0, stroke: 0.08 }, reason: { _tag: 'Attribute', name: 'extent', value: '0' } },
        { fault: 'no stroke', content: '<rect width="24" height="24"/>', weights: { extent: 512, stroke: 0 }, reason: { _tag: 'Attribute', name: 'stroke', value: '0' } },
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
            assert.deepStrictEqual((yield* Effect.flip(IconComposer.build(yield* iconOf(content), weights))).reason, reason);
        }),
    );

    it.effect.each([
        { fault: 'no document', files: {}, reason: { _tag: 'Missing', names: ['icon.json'] } },
        { fault: 'a document that is not JSON', files: { 'icon.json': new TextEncoder().encode('{broken') }, reason: { _tag: 'Malformed', format: 'icon' } },
        { fault: 'a layer whose image is absent', files: { 'icon.json': new TextEncoder().encode('{"groups":[{"layers":[{"image-name":"mark.svg"}]}]}') }, reason: { _tag: 'Missing', names: ['mark.svg'] } },
    ] as const)(
        'refuses to read a bundle with $fault',
        Effect.fnUntraced(function* ({ files, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(IconComposer.decode(files))).reason, reason);
        }),
    );
});
