import { assert, describe, it } from '@effect/vitest';
import { assertFailure } from '@effect/vitest/utils';
import { Master } from '@rasm/iconography/source/master';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Option, Result, Schema, Struct } from 'effect';
import { list, parse } from 'postcss';

// --- [FIXTURES] ------------------------------------------------------------------------

const masterOf = (...input: Parameters<typeof Master.parse>) => Result.getOrThrow(Master.parse(...input));
const svgOf = (content: string, attributes = 'viewBox="0 0 24 24" fill="currentColor"') => `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" ${attributes}>${content}</svg>`;

// --- [TESTS] ---------------------------------------------------------------------------

describe(Master, () => {
    it('reads a title, classes and its source without a byte order mark, from text and from bytes', () => {
        const source = svgOf('<title> Star </title><path class="rail accent" d="M0 0h24v24H0z"/><path class="accent" d="M0 0h1"/>');
        const read = [`\uFEFF${source}`, new TextEncoder().encode(`\uFEFF${source}`)].map((input) => masterOf(input));
        const expected = { title: Option.some('Star'), classes: ['accent', 'rail'], source, findings: [] };
        assert.deepStrictEqual(
            read.map((master) => ({ title: master.title, classes: master.classes, source: master.source, findings: master.findings })),
            [expected, expected],
        );
    });

    it('sizes a drawing by its CSS lengths apart from its viewBox', () => {
        const { size, viewBox, preserveAspectRatio } = masterOf(svgOf('', 'width="1in" height="36pt" viewBox="-10 -5 20 10" preserveAspectRatio="xMinYMax slice"'));
        assert.deepStrictEqual({ size, viewBox, preserveAspectRatio }, { size: { width: 96, height: 48 }, viewBox: Box.make({ x: -10, y: -5, width: 20, height: 10 }), preserveAspectRatio: Option.some({ _tag: 'Uniform', x: 'Min', y: 'Max', fit: 'slice' }) });
    });

    it.each([
        { lengths: 'physical', attributes: 'width="1in" height="36pt" viewBox="-10 -5 20 10"', size: { width: 300, height: 150 } },
        { lengths: 'pixel', attributes: 'width="48" viewBox="0 0 24 12"', size: { width: 48, height: 24 } },
    ])('scales $lengths lengths by resolution as the renderer does', ({ attributes, size }) => {
        assert.deepStrictEqual(masterOf(svgOf('', attributes)).canvas(300).size, size);
    });

    it.each([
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
    ])('verifies $content', ({ svg, findings }) => {
        assert.deepStrictEqual(masterOf(svgOf(svg)).findings, findings);
    });

    it.each([
        { root: 'without a viewBox', opticalSize: 24, attributes: 'width="24" height="24" fill="currentColor"', findings: [Master.Finding.cases.MissingViewBox.make({})] },
        { root: 'wider than high', opticalSize: 32, attributes: 'viewBox="0 0 32 16" fill="currentColor"', findings: [Master.Finding.cases.NonSquare.make({ width: 32, height: 16 })] },
        { root: 'of another size than expected', opticalSize: 16, attributes: 'viewBox="0 0 32 32" fill="currentColor"', findings: [Master.Finding.cases.OpticalSize.make({ expected: 16, received: 32 })] },
        { root: 'without paint', opticalSize: 16, attributes: 'viewBox="0 0 16 16"', findings: [Master.Finding.cases.DefaultPaint.make({})] },
        { root: 'of the size expected', opticalSize: 16, attributes: 'viewBox="0 0 16 16" fill="currentColor"', findings: [] },
    ])('verifies a drawing $root', ({ opticalSize, attributes, findings }) => {
        assert.deepStrictEqual(masterOf(svgOf('<rect width="16" height="16"/>', attributes), { opticalSize: Option.some(opticalSize) }).findings, findings);
    });

    it.each([
        { content: 'the text color beside a fixed one', svg: '<rect fill="currentColor"/><rect style="stroke:#00F"/><style>.a{fill:red}</style>', current: true, fixed: ['#00F', 'red'] },
        { content: 'a fixed color alone', svg: '<rect fill="#00f" stroke="none"/>', current: false, fixed: ['#00f'] },
        { content: 'no color at all', svg: '<rect fill="transparent"/>', current: false, fixed: [] },
    ])('tells the text color from fixed colors in a drawing of $content', ({ svg, current, fixed }) => {
        assert.deepStrictEqual(masterOf(svgOf(svg, 'viewBox="0 0 24 24"')).colors, { current, fixed });
    });

    it('normalizes paints to the text color, parts and transparent paints kept, and removes what executes', () => {
        const raw = masterOf(svgOf('<script>alert(1)</script><a xlink:href="javascript:void(0)" onclick="boom()"><rect fill="#ff0000" style="stroke:#00ff00"/></a><rect class="accent" fill="#339af0"/><rect fill="transparent" stroke="none"/>', 'width="24" height="24"'));
        const normalized = Result.getOrThrow(raw.normalize());
        assert.deepStrictEqual({ findings: normalized.findings, viewBox: normalized.root.attributes['viewBox'] }, { findings: [], viewBox: '0 0 24 24' });
        assert.deepStrictEqual(
            normalized
                .elements()
                .filter(({ localName }) => localName === 'rect')
                .map(({ attributes }) => attributes),
            [
                { fill: 'currentColor', style: 'stroke:currentColor' },
                { class: 'accent', fill: '#339af0' },
                { fill: 'transparent', stroke: 'none' },
            ],
        );
    });

    it.each([
        { request: 'rounds coordinates and keeps the title', plugins: [], title: Option.some('Star') },
        { request: 'rounds coordinates and runs the plugins of its caller', plugins: ['removeTitle' as const], title: Option.none() },
    ])('optimizes a drawing: $request', ({ plugins, title }) => {
        const optimized = Result.getOrThrow(masterOf(svgOf('<title>Star</title><path d="M1.234567 2.345678L23 20"/>')).optimize({ floatPrecision: 1, plugins }));
        const paths = optimized.elements().filter(({ localName }) => localName === 'path');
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
    });

    it.prop('embeds its source in a CSS image that a CSS and a URL parser read back whole, spaces and punctuation as written', { title: Schema.String }, ({ title }) => {
        const source = svgOf(`<title>${title.replaceAll(/[\p{C}&<]/gv, '')} 100% "sharp", Ada's (45)</title>\n<rect fill="#123456"/>`);
        const css = masterOf(source).toCssUrl();
        const [mask] = parse(`mask: ${css} center / contain`)
            .nodes.filter((node) => node.type === 'decl')
            .flatMap(({ value }) => list.space(value));
        const { pathname, search } = new URL(String(mask).slice('url("'.length, -2));
        assert.strictEqual(decodeURIComponent(`${pathname}${search}`), `image/svg+xml,${source}`);
        assert.notMatch(css, /%(?:20|27|28|29|2c|2f|3a|3d)/iv);
    });

    it.each([
        { fault: 'another root element', input: '<html xmlns="http://www.w3.org/1999/xhtml"/>', reason: { _tag: 'Malformed', format: 'svg' } },
        { fault: 'an unclosed element', input: '<svg xmlns="http://www.w3.org/2000/svg"><g></svg>', reason: { _tag: 'Malformed', format: 'svg' } },
        { fault: 'no text', input: '', reason: { _tag: 'Malformed', format: 'svg' } },
        { fault: 'bytes that are not UTF-8', input: Uint8Array.of(0xff, 0xfe, 0xfd), reason: { _tag: 'Malformed', format: 'svg' } },
        { fault: 'a viewBox without width', input: svgOf('', 'viewBox="0 0 0 24"'), reason: { _tag: 'Attribute', name: 'viewBox', value: '0 0 0 24' } },
        { fault: 'no size at all', input: svgOf('', ''), reason: { _tag: 'Attribute', name: 'viewBox' } },
        { fault: 'a width of zero', input: svgOf('', 'width="0" height="24"'), reason: { _tag: 'Attribute', name: 'width', value: '0' } },
        { fault: 'an unknown alignment', input: svgOf('', 'viewBox="0 0 24 24" preserveAspectRatio="bogus"'), reason: { _tag: 'Attribute', name: 'preserveAspectRatio', value: 'bogus' } },
    ] as const)('refuses $fault', ({ input, reason }) => {
        assertFailure(Result.mapError(Master.parse(input), Struct.get('reason')), reason);
    });
});
