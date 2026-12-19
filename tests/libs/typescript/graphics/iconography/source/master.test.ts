import { createHash } from 'node:crypto';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Master } from '@rasm/iconography/source/master';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Layer, Option, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { list, parse } from 'postcss';

// --- [OPERATIONS] ----------------------------------------------------------------------

const svgOf = (content: string, attributes = 'viewBox="0 0 24 24" fill="currentColor"') => `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" ${attributes}>${content}</svg>`;

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.merge(layer, Digest.layerWebCrypto))('Master', (suite) => {
    suite.effect(
        'reads a title, classes, and the hash of its source without a byte order mark',
        Effect.fnUntraced(function* () {
            const source = svgOf('<title> Star </title><path class="rail accent" d="M0 0h24v24H0z"/><path class="accent" d="M0 0h1"/>');
            const { title, classes, usesCurrentColor, digest, findings } = yield* Master.parse(`\uFEFF${source}`);
            assert.deepStrictEqual({ title, classes, usesCurrentColor, digest, findings }, { title: Option.some('Star'), classes: ['accent', 'rail'], usesCurrentColor: true, digest: createHash('sha256').update(source).digest('hex'), findings: [] });
        }),
    );

    suite.effect(
        'sizes a drawing by its CSS lengths apart from its viewBox',
        Effect.fnUntraced(function* () {
            const { size, viewBox, preserveAspectRatio } = yield* Master.parse(svgOf('', 'width="1in" height="36pt" viewBox="-10 -5 20 10" preserveAspectRatio="xMinYMax slice"'));
            assert.deepStrictEqual({ size, viewBox, preserveAspectRatio }, { size: { width: 96, height: 48 }, viewBox: Box.make({ x: -10, y: -5, width: 20, height: 10 }), preserveAspectRatio: Option.some({ _tag: 'Uniform', x: 'Min', y: 'Max', fit: 'slice' }) });
        }),
    );

    suite.effect.each([
        { content: 'a script', svg: '<script>alert(1)</script>', findings: [Master.Finding.cases.ScriptElement.make({})] },
        { content: 'an event handler', svg: '<rect onclick="boom()"/>', findings: [Master.Finding.cases.EventHandler.make({ attribute: 'onclick' })] },
        { content: 'a JavaScript link', svg: '<a xlink:href="javascript:void(0)"/>', findings: [Master.Finding.cases.ExecutableUrl.make({ scheme: 'javascript' })] },
        { content: 'a VBScript link', svg: '<a href="vbscript:msgbox(1)"/>', findings: [Master.Finding.cases.ExecutableUrl.make({ scheme: 'vbscript' })] },
        { content: 'a link to HTML data', svg: '<a href="data:text/html,&lt;script/&gt;"/>', findings: [Master.Finding.cases.ExecutableUrl.make({ scheme: 'data' })] },
        { content: 'a remote image', svg: '<image href="https://example.com/a.png"/>', findings: [Master.Finding.cases.ExternalImage.make({ href: 'https://example.com/a.png' })] },
        { content: 'an image beside the file', svg: '<image href="local/a.png"/>', findings: [Master.Finding.cases.ExternalImage.make({ href: 'local/a.png' })] },
        { content: 'a remote image in a filter', svg: '<filter><feImage xlink:href="https://example.com/b.png"/></filter>', findings: [Master.Finding.cases.ExternalImage.make({ href: 'https://example.com/b.png' })] },
        { content: 'an embedded image', svg: '<image href="data:image/png;base64,AA=="/>', findings: [] },
        { content: 'an image of its own element', svg: '<image href="#local"/>', findings: [] },
        { content: 'fixed paints', svg: '<rect fill="#ff0000" style="stroke:#00ff00"/>', findings: [Master.Finding.cases.FixedColor.make({ attribute: 'fill', value: '#ff0000' }), Master.Finding.cases.FixedColor.make({ attribute: 'stroke', value: '#00ff00' })] },
        { content: 'a fixed paint of a part', svg: '<rect class="accent" fill="#339af0"/>', findings: [] },
        { content: 'transparent paints', svg: '<rect fill="transparent" stroke="none"/>', findings: [] },
    ])(
        'audits $content',
        Effect.fnUntraced(function* ({ svg, findings }) {
            assert.deepStrictEqual((yield* Master.parse(svgOf(svg))).findings, findings);
        }),
    );

    suite.effect.each([
        { root: 'without a viewBox', file: 'star.svg', attributes: 'width="24" height="24" fill="currentColor"', findings: [Master.Finding.cases.MissingViewBox.make({})] },
        { root: 'wider than high', file: 'star.svg', attributes: 'viewBox="0 0 32 16" fill="currentColor"', findings: [Master.Finding.cases.NonSquare.make({ width: 32, height: 16 })] },
        { root: 'of another size than its file names', file: 'star-16.svg', attributes: 'viewBox="0 0 32 32" fill="currentColor"', findings: [Master.Finding.cases.OpticalSize.make({ expected: 16, received: 32 })] },
        { root: 'without paint', file: 'star.svg', attributes: 'viewBox="0 0 16 16"', findings: [Master.Finding.cases.DefaultPaint.make({})] },
        { root: 'of the size its file names', file: 'star-16.svg', attributes: 'viewBox="0 0 16 16" fill="currentColor"', findings: [] },
    ])(
        'audits a drawing $root',
        Effect.fnUntraced(function* ({ file, attributes, findings }) {
            assert.deepStrictEqual((yield* Master.parse(svgOf('<rect width="16" height="16"/>', attributes), { sourcePath: Option.some(`/icons/${file}`) })).findings, findings);
        }),
    );

    suite.effect(
        'normalizes paints to the text color, parts and transparent paints kept, and removes what executes',
        Effect.fnUntraced(function* () {
            const raw = yield* Master.parse(svgOf('<script>alert(1)</script><a xlink:href="javascript:void(0)" onclick="boom()"><rect fill="#ff0000" style="stroke:#00ff00"/></a><rect class="accent" fill="#339af0"/><rect fill="transparent" stroke="none"/>', 'width="24" height="24"'));
            const { root, findings } = yield* raw.normalize();
            assert.deepStrictEqual({ findings, viewBox: root.attributes['viewBox'] }, { findings: [], viewBox: '0 0 24 24' });
            assert.deepStrictEqual(
                Master.descendants(root)
                    .filter(({ localName }) => localName === 'rect')
                    .map(({ attributes }) => attributes),
                [
                    { fill: 'currentColor', style: 'stroke:currentColor' },
                    { class: 'accent', fill: '#339af0' },
                    { fill: 'transparent', stroke: 'none' },
                ],
            );
        }),
    );

    suite.effect.each([
        { request: 'rounds coordinates and keeps the title', removeTitle: false, title: Option.some('Star') },
        { request: 'rounds coordinates and removes the title', removeTitle: true, title: Option.none() },
    ])(
        'optimizes a drawing: $request',
        Effect.fnUntraced(function* ({ removeTitle, title }) {
            const optimized = yield* (yield* Master.parse(svgOf('<title>Star</title><path d="M1.234567 2.345678L23 20"/>'))).optimize({ floatPrecision: 1, removeTitle });
            const paths = Master.descendants(optimized.root).filter(({ localName }) => localName === 'path');
            assert.deepStrictEqual(optimized.title, title);
            assert.deepStrictEqual(
                paths.map(({ attributes }) => Schema.decodeUnknownSync(Path.Svg)(attributes['d']).toPolygons()),
                [
                    [
                        [
                            { x: 1.2, y: 2.3 },
                            { x: 23, y: 20 },
                        ],
                    ],
                ],
            );
        }),
    );

    suite.effect(
        'embeds its source in a CSS mask a URL parser reads back whole',
        Effect.fnUntraced(function* () {
            const source = svgOf('<title>100% "sharp"</title>\n<rect fill="#123456"/>');
            const mask = parse((yield* Master.parse(source)).toCssMask()).nodes.flatMap((node) => (node.type === 'decl' ? [{ property: node.prop, parts: list.space(node.value) }] : []));
            assert.deepStrictEqual(
                mask.map(({ property, parts: [image = '', ...placement] }) => ({ property, placement, source: decodeURIComponent(new URL(image.replace(/^url\("(?<uri>[^"]*)"\)$/v, '$<uri>')).pathname) })),
                [{ property: 'mask', placement: ['center', '/', 'contain', 'no-repeat'], source: `image/svg+xml,${source}` }],
            );
        }),
    );

    suite.effect.each([
        { fault: 'another root element', input: '<html xmlns="http://www.w3.org/1999/xhtml"/>', reason: { _tag: 'Malformed', format: 'svg' } },
        { fault: 'an unclosed element', input: '<svg xmlns="http://www.w3.org/2000/svg"><g></svg>', reason: { _tag: 'Malformed', format: 'svg' } },
        { fault: 'no text', input: '', reason: { _tag: 'Malformed', format: 'svg' } },
        { fault: 'bytes that are not UTF-8', input: Uint8Array.of(0xff, 0xfe, 0xfd), reason: { _tag: 'Malformed', format: 'svg' } },
        { fault: 'a viewBox without width', input: svgOf('', 'viewBox="0 0 0 24"'), reason: { _tag: 'Attribute', name: 'viewBox', value: '0 0 0 24' } },
        { fault: 'no size at all', input: svgOf('', ''), reason: { _tag: 'Attribute', name: 'viewBox' } },
        { fault: 'a width of zero', input: svgOf('', 'width="0" height="24"'), reason: { _tag: 'Attribute', name: 'width', value: '0' } },
        { fault: 'an unknown alignment', input: svgOf('', 'viewBox="0 0 24 24" preserveAspectRatio="bogus"'), reason: { _tag: 'Attribute', name: 'preserveAspectRatio', value: 'bogus' } },
    ] as const)(
        'refuses $fault',
        Effect.fnUntraced(function* ({ input, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(Master.parse(input))).reason, reason);
        }),
    );
});
