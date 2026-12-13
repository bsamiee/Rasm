import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Effect, Layer, Option, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { type ChildNode, parse } from 'postcss';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_LAYER = Layer.merge(layer, Digest.layerWebCrypto);
const WHITE = Color.of(Color.gamuts.sRGB.space, [1, 1, 1]);
const BLACK = Color.of(Color.gamuts.sRGB.space, [0, 0, 0]);
const CANVAS = { viewBox: Box.make({ x: 0, y: 0, width: 24, height: 24 }), size: { width: 24, height: 24 } } as const;
const INK_EXTENT = Effect.succeedSome({ bounds: Box.make({ x: 4, y: 4, width: 12, height: 12 }), centroid: Point.of(10, 10), radius: 8 });

// --- [OPERATIONS] ----------------------------------------------------------------------

const flattenCss = (nodes: readonly ChildNode[]): readonly ChildNode[] => nodes.flatMap((node) => (node.type === 'rule' || node.type === 'atrule' ? [node, ...flattenCss(node.nodes ?? [])] : [node]));

const inspectCss = (css: string) => {
    const all = flattenCss(parse(css).nodes);
    return {
        selectors: all.flatMap((node) => (node.type === 'rule' ? [node.selector] : [])),
        mediaParams: all.flatMap((node) => (node.type === 'atrule' && node.name === 'media' ? [node.params] : [])),
        declarations: all.flatMap((node) => (node.type === 'decl' ? [`${node.prop}:${node.value}`] : [])),
    } as const;
};

// --- [TESTS] ---------------------------------------------------------------------------

describe(Theme, () => {
    it.effect('decodes color inputs, resolves part tone with opacity multiplication, and verifies contrast', () =>
        Effect.gen(function* () {
            const light = yield* Schema.decodeEffect(Theme)({
                color: '#111111',
                parts: {
                    accent: { fill: '#2266cc', stroke: '#003388', opacity: 0.5, fillOpacity: 0.5, strokeOpacity: 0.8 },
                    faint: { fill: '#f2f2f2' },
                },
            });
            const fillTone = light.tone('fill', 'accent');
            const strokeTone = light.tone('stroke', 'accent');
            const fallbackTone = light.tone('fill', 'unknown');
            assert.closeTo(fillTone.alpha ?? 1, 0.25, 1e-9);
            assert.closeTo(strokeTone.alpha ?? 1, 0.4, 1e-9);
            assert.isTrue(fallbackTone.equals(light.color));

            const findings = light.verify([WHITE], { WCAG21: 3 });
            assert.strictEqual(findings.length, 3);
            assert.isTrue(findings.some((finding) => Option.getOrUndefined(finding.part) === 'faint' && finding.property === 'fill'));
            assert.isTrue(findings.some((finding) => Option.getOrUndefined(finding.part) === 'accent' && finding.property === 'fill'));
            assert.isTrue(findings.some((finding) => Option.getOrUndefined(finding.part) === 'accent' && finding.property === 'stroke'));

            const highContrast = Theme.make({ color: BLACK });
            assert.deepStrictEqual(highContrast.verify([WHITE], { WCAG21: 4.5, APCA: 60 }), []);
        }),
    );

    it('emits parseable CSS for Theme.toCss and light-dark paints with wide-gamut P3 media in Theme.adaptiveCss', () => {
        const p3Red = Color.of(Color.gamuts.P3.space, [1, 0, 0]);
        const light = Theme.make({ color: BLACK, parts: { accent: { fill: p3Red } } });
        const dark = Theme.make({ color: WHITE, parts: { accent: { fill: Color.of(Color.gamuts.P3.space, [0, 1, 0]) } } });

        const baseCss = inspectCss(light.toCss());
        assert.deepStrictEqual(baseCss.selectors, ['svg', '.accent']);
        assert.deepStrictEqual(baseCss.mediaParams, []);

        const adaptiveCss = inspectCss(Theme.adaptiveCss({ light, dark }));
        assert.isTrue(adaptiveCss.mediaParams.some((params) => params.includes('p3')));
        assert.include(adaptiveCss.declarations, 'color-scheme:light dark');
        assert.isTrue(adaptiveCss.declarations.some((decl) => decl.includes('light-dark(')));
        assert.isTrue(adaptiveCss.declarations.some((decl) => decl.includes('display-p3')));
    });

    it.effect('rejects invalid Theme part names and empty parts', () =>
        Effect.gen(function* () {
            const [badName, emptyPart] = yield* Effect.all([Effect.flip(Schema.decodeEffect(Theme)({ color: '#000', parts: { '1invalid': { fill: '#fff' } } })), Effect.flip(Schema.decodeEffect(Theme)({ color: '#000', parts: { accent: {} } }))]);
            assert.instanceOf(badName, Schema.SchemaError);
            assert.instanceOf(emptyPart, Schema.SchemaError);
        }),
    );
});

it.layer(BASE_LAYER)('Frame', (suite) => {
    suite.effect('computes targetWidth and viewports across all five Frame modes and Frame.square', () =>
        Effect.gen(function* () {
            const intrinsic = Frame.cases.Intrinsic.make({});
            const pixelGrid = Frame.cases.PixelGrid.make({ width: 50, fit: Frame.Fit.cases.Snapped.make({ minimum: 2 }) });
            const opticalPad = Frame.cases.OpticalPad.make({ width: 64, padding: 1 / 8, background: WHITE });
            const contain = Frame.cases.Contain.make({ width: 64, height: 32, padding: 1 / 8 });
            const inscribed = Frame.cases.Inscribed.make({ width: 100, radius: 2 / 5, background: WHITE });

            assert.isTrue(Option.isNone(Frame.targetWidth(intrinsic)));
            assert.strictEqual(Option.getOrThrow(Frame.targetWidth(pixelGrid)), 50);
            assert.strictEqual(Option.getOrThrow(Frame.targetWidth(opticalPad)), 48);
            assert.strictEqual(Option.getOrThrow(Frame.targetWidth(contain)), 24);
            assert.strictEqual(Option.getOrThrow(Frame.targetWidth(inscribed)), 80);

            const [vpIntrinsic, vpGrid, vpOptical, vpContain, vpInscribed] = yield* Effect.all([
                Frame.viewport(intrinsic, CANVAS, INK_EXTENT),
                Frame.viewport(pixelGrid, CANVAS, INK_EXTENT),
                Frame.viewport(opticalPad, CANVAS, INK_EXTENT),
                Frame.viewport(contain, CANVAS, INK_EXTENT),
                Frame.viewport(inscribed, CANVAS, INK_EXTENT),
            ]);

            assert.deepStrictEqual(vpIntrinsic.viewBox, CANVAS.viewBox);
            assert.isTrue(Option.isNone(vpIntrinsic.placement));

            assert.deepStrictEqual(vpGrid.size, { width: 50, height: 50 });
            assert.closeTo(vpGrid.viewBox.width, 25, 1e-9);
            assert.strictEqual(Option.getOrThrow(vpGrid.placement).fit._tag, 'Snapped');

            assert.deepStrictEqual(vpOptical.size, { width: 64, height: 64 });
            assert.closeTo(vpOptical.viewBox.center.x, 10, 1e-9);
            assert.closeTo(vpOptical.viewBox.center.y, 10, 1e-9);
            assert.closeTo(vpOptical.viewBox.width, 16, 1e-9);
            assert.isTrue(Option.getOrThrow(vpOptical.background).equals(WHITE));

            assert.deepStrictEqual(vpContain.size, { width: 64, height: 32 });
            assert.closeTo(vpContain.viewBox.height, 32, 1e-9);
            assert.closeTo(vpContain.viewBox.width, 64, 1e-9);

            assert.deepStrictEqual(vpInscribed.size, { width: 100, height: 100 });
            assert.closeTo(vpInscribed.viewBox.center.x, 10, 1e-9);
            assert.closeTo(vpInscribed.viewBox.width, 20, 1e-9);

            const [sqMaster, rectMaster] = yield* Effect.all([
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect width="24" height="24"/></svg>'),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 16" fill="currentColor"><rect width="32" height="16"/></svg>'),
            ]);
            assert.strictEqual(Frame.square(sqMaster, 32)._tag, 'PixelGrid');
            assert.strictEqual(Frame.square(rectMaster, 32)._tag, 'Contain');

            const [badPad, badRadius] = yield* Effect.all([Effect.flip(Schema.decodeEffect(Frame)({ _tag: 'OpticalPad', width: 32, padding: 0.5 })), Effect.flip(Schema.decodeEffect(Frame)({ _tag: 'Inscribed', width: 32, radius: 0.6 }))]);
            assert.instanceOf(badPad, Schema.SchemaError);
            assert.instanceOf(badRadius, Schema.SchemaError);
        }),
    );
});
