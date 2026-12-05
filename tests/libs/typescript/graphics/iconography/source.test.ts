import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it, layer as withLayer } from '@effect/vitest';
import { IconographyError } from '@rasm/iconography/error';
import { Icon } from '@rasm/iconography/source/icon';
import { Master } from '@rasm/iconography/source/master';
import { Effect, ErrorReporter, FileSystem, Option, Path } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIMPLE_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><title>Star</title><path class="accent" d="M0 0h24v24H0z"/></svg>';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sizedSvg = (width: number, height = width) => `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${String(width)} ${String(height)}" fill="currentColor"><rect width="${String(width)}" height="${String(height)}"/></svg>`;

// --- [TESTS] ---------------------------------------------------------------------------

describe(IconographyError, () => {
    it.effect(
        'normalizes whitespace in detail and subject and maps ErrorReporter severity',
        Effect.fnUntraced(function* () {
            const unreadable = yield* Effect.flip(IconographyError.of({ _tag: 'Unreadable', detail: '   ' }, '  icon.svg  ')());
            const unsupported = yield* Effect.flip(IconographyError.of({ _tag: 'Unsupported', detail: ' bad dpi ' }, '   ')());
            const render = yield* Effect.flip(IconographyError.of({ _tag: 'Render', tool: 'resvg' }, 'mark.svg')());
            assert.deepStrictEqual(
                {
                    unreadable: { reason: unreadable.reason, message: unreadable.message, severity: unreadable[ErrorReporter.severity] },
                    unsupported: { reason: unsupported.reason, message: unsupported.message, severity: unsupported[ErrorReporter.severity] },
                    render: { reason: render.reason, message: render.message, severity: render[ErrorReporter.severity] },
                },
                {
                    unreadable: { reason: { _tag: 'Unreadable' }, message: 'icon.svg unreadable', severity: 'Info' },
                    unsupported: { reason: { _tag: 'Unsupported', detail: 'bad dpi' }, message: 'unsupported bad dpi', severity: 'Info' },
                    render: { reason: { _tag: 'Render', tool: 'resvg' }, message: 'mark.svg render resvg', severity: 'Warn' },
                },
            );
        }),
    );
});

describe(Master, () => {
    it.effect(
        'parses viewBox, CSS lengths, classes, currentColor, title, BOM, and data URIs',
        Effect.fnUntraced(function* () {
            const master = yield* Master.parse(`\uFEFF${SIMPLE_SVG}`, { subject: 'star.svg' });
            const physical = yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" width="1in" height="72pt" viewBox="-10 -5 20 20"><rect x="-5" y="-5" width="10" height="10"/></svg>');
            const percent = yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" width="50%" height="50%" viewBox="0 0 24 24"><rect width="24" height="24"/></svg>');
            assert.deepStrictEqual(
                {
                    viewBox: master.viewBox,
                    size: master.size,
                    classes: master.classes,
                    usesCurrentColor: master.usesCurrentColor,
                    title: Option.getOrUndefined(master.title),
                    findings: master.findings,
                    physicalSize: physical.size,
                    physicalViewBox: physical.viewBox,
                    percentSize: percent.size,
                },
                {
                    viewBox: { x: 0, y: 0, width: 24, height: 24 },
                    size: { width: 24, height: 24 },
                    classes: ['accent'],
                    usesCurrentColor: true,
                    title: 'Star',
                    findings: [],
                    physicalSize: { width: 96, height: 96 },
                    physicalViewBox: { x: -10, y: -5, width: 20, height: 20 },
                    percentSize: { width: 24, height: 24 },
                },
            );
            const uri = master.toDataUri();
            assert.strictEqual(uri.startsWith('data:image/svg+xml,'), true);
            assert.strictEqual(uri.includes('#'), false);
            assert.strictEqual(decodeURIComponent(uri.slice('data:image/svg+xml,'.length)), SIMPLE_SVG);
        }),
    );

    it.effect(
        'reports all five audit finding kinds and skips safe references and classed paints',
        Effect.fnUntraced(function* () {
            const audited = yield* Master.parse(
                [
                    '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="32" height="16">',
                    '<script>alert(1)</script>',
                    '<a xlink:href="javascript:void(0)" onclick="boom()"><rect fill="#ff0000" style="stroke: #00ff00 !important"/></a>',
                    '<rect class="accent" fill="#339af0"/>',
                    '<image href="https://example.com/a.png"/>',
                    '<image href="data:image/png;base64,AA=="/>',
                    '<feImage href="external.png"/>',
                    '<feImage href="#local"/>',
                    '</svg>',
                ].join(''),
            );
            assert.deepStrictEqual(
                audited.findings.map((finding) => finding._tag),
                ['MissingViewBox', 'NonSquare', 'Scripted', 'Scripted', 'Scripted', 'FixedColor', 'FixedColor', 'ExternalImage', 'ExternalImage'],
            );
        }),
    );

    it.effect(
        'optimizes SVG while preserving part classes and stripping scripts',
        Effect.fnUntraced(function* () {
            const master = yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><style>.accent { fill: #339af0; }</style><script>alert(1)</script><rect class="accent" width="24" height="24"/></svg>');
            const optimized = yield* master.optimize();
            assert.deepStrictEqual(optimized.classes, ['accent']);
            assert.strictEqual(
                optimized.findings.some(({ _tag }) => _tag === 'Scripted'),
                false,
            );
        }),
    );

    it.effect(
        'rejects malformed XML, non-SVG roots, and invalid dimensions with Unreadable',
        Effect.fnUntraced(function* () {
            const malformed = yield* Effect.flip(Master.parse('<svg><broken></svg>', { subject: 'broken.svg' }));
            const html = yield* Effect.flip(Master.parse('<html></html>', { subject: 'page.html' }));
            const badBox = yield* Effect.flip(Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 -1 24"/>', { subject: 'neg.svg' }));
            assert.deepStrictEqual(
                [
                    [malformed.reason._tag, malformed.subject],
                    [html.reason._tag, html.subject],
                    [badBox.reason._tag, badBox.subject],
                ],
                [
                    ['Unreadable', 'broken.svg'],
                    ['Unreadable', 'page.html'],
                    ['Unreadable', 'neg.svg'],
                ],
            );
        }),
    );
});

withLayer(layer, { excludeTestServices: true })('Icon', (live) => {
    live.effect(
        'orders masters canonically and selects the master maximizing integer pixel coverage',
        Effect.fnUntraced(function* () {
            const [m12, m16, m24] = yield* Effect.all([Master.parse(sizedSvg(12)), Master.parse(sizedSvg(16)), Master.parse(sizedSvg(24))]);
            const icon = Icon.of(m24, m12, m16);
            assert.deepStrictEqual(
                {
                    widths: icon.masters.map(({ size: { width } }) => width),
                    smallest: icon.smallest.size.width,
                    largest: icon.largest.size.width,
                    at40: icon.select(40).size.width,
                    at48: icon.select(48).size.width,
                    at8: icon.select(8).size.width,
                    atInfinity: icon.select(Number.POSITIVE_INFINITY).size.width,
                    atZero: icon.select(0).size.width,
                    atNaN: icon.select(Number.NaN).size.width,
                },
                {
                    widths: [12, 16, 24],
                    smallest: 12,
                    largest: 24,
                    at40: 12,
                    at48: 24,
                    at8: 12,
                    atInfinity: 24,
                    atZero: 12,
                    atNaN: 12,
                },
            );
        }),
    );

    live.effect(
        'loads masters from a directory, skips subdirectories, resolves symlinks, and escapes regex stems',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const dir = yield* fs.makeTempDirectoryScoped();
            const target = path.join(dir, 'linked-source.svg');
            yield* fs.writeFileString(path.join(dir, 'icon+1.svg'), sizedSvg(24));
            yield* fs.writeFileString(target, sizedSvg(16));
            yield* fs.symlink(target, path.join(dir, 'icon+1-16.svg'));
            yield* fs.makeDirectory(path.join(dir, 'icon+1-32.svg'));
            const loaded = yield* Icon.fromDirectory(dir, 'icon+1');
            assert.deepStrictEqual(
                loaded.masters.map(({ size: { width } }) => width),
                [16, 24],
            );
            assert.strictEqual(Option.getOrUndefined(loaded.largest.baseDir), dir);
            const badStem = yield* Effect.flip(Icon.fromDirectory(dir, '../escape'));
            assert.strictEqual(badStem.reason._tag, 'Unsupported');
        }),
    );
});
