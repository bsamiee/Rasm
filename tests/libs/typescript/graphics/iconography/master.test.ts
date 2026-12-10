import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Master } from '@rasm/iconography/source/master';
import { MasterFile } from '@rasm/iconography/source/master-file';
import { Path as VectorPath } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, FileSystem, Layer, Option, Path, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { Xml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_LAYER = Layer.merge(layer, Digest.layerWebCrypto);
const CLEAN_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><title>Star</title><path class="accent" d="M0 0h24v24H0z"/></svg>';

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(BASE_LAYER)('Master & MasterFile', (suite) => {
    suite.effect('parses clean, BOM-prefixed, and physical-unit masters with accurate metadata', () =>
        Effect.gen(function* () {
            const [clean, physical] = yield* Effect.all([
                Master.parse(`\uFEFF${CLEAN_SVG}`, { sourcePath: Option.some('star.svg') }),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" width="1in" height="72pt" viewBox="-10 -5 20 20" preserveAspectRatio="xMidYMid slice" fill="currentColor"><rect x="-5" y="-5" width="10" height="10"/></svg>'),
            ]);
            assert.deepStrictEqual(clean.size, { width: 24, height: 24 });
            assert.deepStrictEqual(clean.viewBox, Box.make({ x: 0, y: 0, width: 24, height: 24 }));
            assert.deepStrictEqual(clean.classes, ['accent']);
            assert.isTrue(clean.usesCurrentColor);
            assert.strictEqual(Option.getOrThrow(clean.title), 'Star');
            assert.strictEqual(Option.getOrThrow(clean.sourcePath), 'star.svg');
            assert.deepStrictEqual(clean.findings, []);
            assert.strictEqual(clean.digest, '51ddb36f6f960eb87516fb42b183ef1dd5f8f8de83b5155d676a8d708b49f9f8');

            assert.deepStrictEqual(physical.size, { width: 96, height: 96 });
            assert.deepStrictEqual(physical.viewBox, Box.make({ x: -10, y: -5, width: 20, height: 20 }));
            assert.isTrue(Option.isSome(physical.preserveAspectRatio));
            assert.deepStrictEqual(physical.findings, []);
        }),
    );

    suite.effect('audits all ten Master.Finding variants including OpticalSize, DefaultPaint, and feImage', () =>
        Effect.gen(function* () {
            const dirtySvg = [
                '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="32" height="16">',
                '<script>alert(1)</script>',
                '<a xlink:href="javascript:void(0)" onclick="boom()"><rect fill="#ff0000" style="stroke:#00ff00"/></a>',
                '<rect class="accent" fill="#339af0"/>',
                '<image href="https://example.com/a.png"/>',
                '<filter id="f"><feImage xlink:href="https://example.com/b.png"/></filter>',
                '<image href="data:image/png;base64,AA=="/>',
                '</svg>',
            ].join('');
            const [dirty, unpainted, mismatchedSize] = yield* Effect.all([
                Master.parse(dirtySvg),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="M0 0h24v24H0z"/></svg>'),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32" fill="currentColor"><rect width="32" height="32"/></svg>', { sourcePath: Option.some('/icons/star-16.svg') }),
            ]);
            assert.deepStrictEqual(dirty.findings, [
                Master.Finding.cases.MissingViewBox.make({}),
                Master.Finding.cases.NonSquare.make({ width: 32, height: 16 }),
                Master.Finding.cases.ScriptElement.make({}),
                Master.Finding.cases.ExecutableUrl.make({ scheme: 'javascript' }),
                Master.Finding.cases.EventHandler.make({ attribute: 'onclick' }),
                Master.Finding.cases.FixedColor.make({ attribute: 'fill', value: '#ff0000' }),
                Master.Finding.cases.FixedColor.make({ attribute: 'stroke', value: '#00ff00' }),
                Master.Finding.cases.ExternalImage.make({ href: 'https://example.com/a.png' }),
                Master.Finding.cases.ExternalImage.make({ href: 'https://example.com/b.png' }),
            ]);
            assert.deepStrictEqual(unpainted.findings, [Master.Finding.cases.DefaultPaint.make({})]);
            assert.deepStrictEqual(mismatchedSize.findings, [Master.Finding.cases.OpticalSize.make({ expected: 16, received: 32 })]);
        }),
    );

    suite.effect('normalizes fixed paints to currentColor while preserving classed parts and strips active scripts', () =>
        Effect.gen(function* () {
            const raw = [
                '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="24" height="24">',
                '<script>alert(1)</script>',
                '<a xlink:href="javascript:void(0)" onclick="boom()"><rect id="plain" fill="#ff0000" style="stroke:#00ff00"/></a>',
                '<rect id="accent" class="accent" fill="#339af0"/>',
                '<rect id="clear" fill="transparent" stroke="none"/>',
                '</svg>',
            ].join('');
            const normalized = yield* (yield* Master.parse(raw)).normalize();
            const descendants = Master.descendants(normalized.root);
            const byId = new Map(
                descendants.flatMap((el) =>
                    Xml.attribute(el, '', 'id').pipe(
                        Option.map((id) => [id, el] as const),
                        Option.toArray,
                    ),
                ),
            );
            assert.strictEqual(Option.getOrThrow(Xml.attribute(normalized.root, '', 'viewBox')), '0 0 24 24');
            assert.isFalse(descendants.some(({ localName }) => localName === 'script'));
            assert.strictEqual(Option.getOrThrow(Xml.attribute(Option.getOrThrow(Option.fromUndefinedOr(byId.get('plain'))), '', 'fill')), 'currentColor');
            assert.strictEqual(Option.getOrThrow(Xml.attribute(Option.getOrThrow(Option.fromUndefinedOr(byId.get('plain'))), '', 'style')), 'stroke:currentColor');
            assert.strictEqual(Option.getOrThrow(Xml.attribute(Option.getOrThrow(Option.fromUndefinedOr(byId.get('accent'))), '', 'fill')), '#339af0');
            assert.strictEqual(Option.getOrThrow(Xml.attribute(Option.getOrThrow(Option.fromUndefinedOr(byId.get('clear'))), '', 'fill')), 'transparent');
            assert.deepStrictEqual(normalized.findings, []);
            assert.isTrue(normalized.usesCurrentColor);
        }),
    );

    suite.effect('optimizes precision and optional title removal and encodes data URI and CSS helpers', () =>
        Effect.gen(function* () {
            const verbose = yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><title>Star</title><path d="M1.234567 2.345678L23 20"/></svg>');
            const [keptTitle, strippedTitle] = yield* Effect.all([verbose.optimize({ floatPrecision: 1 }), verbose.optimize({ floatPrecision: 1, removeTitle: true })]);
            assert.strictEqual(Option.getOrThrow(keptTitle.title), 'Star');
            assert.isTrue(Option.isNone(strippedTitle.title));
            const pathData = Option.getOrThrow(Option.fromUndefinedOr(Master.descendants(keptTitle.root).find(({ localName }) => localName === 'path')?.attributes['d']));
            const path = yield* Schema.decodeEffect(VectorPath.Svg)(pathData);
            const bounds = Option.getOrThrow(path.bounds());
            assert.closeTo(bounds.x, 1.2, 1e-9);
            assert.closeTo(bounds.y, 2.3, 1e-9);
            assert.closeTo(bounds.x + bounds.width, 23, 0.1);
            assert.closeTo(bounds.y + bounds.height, 20, 0.1);

            const dataUri = keptTitle.toDataUri();
            assert.isTrue(dataUri.startsWith('data:image/svg+xml,'));
            assert.strictEqual(decodeURIComponent(dataUri.slice('data:image/svg+xml,'.length)), keptTitle.source.trim());
            assert.strictEqual(keptTitle.toCssUrl(), `url("${dataUri}")`);
            assert.strictEqual(keptTitle.toCssMask(), `mask: url("${dataUri}") center / contain no-repeat`);
        }),
    );

    suite.effect('reads masters from disk and rejects malformed XML, invalid UTF-8, and bad attributes', () =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const dir = yield* fs.makeTempDirectoryScoped();
            const svgPath = path.join(dir, 'badge-24.svg');
            const badUtf8Path = path.join(dir, 'bad.svg');
            yield* fs.writeFileString(svgPath, CLEAN_SVG);
            yield* fs.writeFile(badUtf8Path, Uint8Array.from([0xff, 0xfe, 0xfd]));

            const loaded = yield* Master.fromFile(svgPath);
            assert.strictEqual(Option.getOrThrow(loaded.sourcePath), svgPath);
            assert.deepStrictEqual(loaded.findings, []);

            const [badUtf8, nonSvg, zeroBox, badPar, badXml] = yield* Effect.all([
                Effect.flip(Master.fromFile(badUtf8Path)),
                Effect.flip(Master.parse('<html xmlns="http://www.w3.org/1999/xhtml"/>')),
                Effect.flip(Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 0 24"/>')),
                Effect.flip(Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" preserveAspectRatio="bogus"/>')),
                Effect.flip(Master.parse('<svg xmlns="http://www.w3.org/2000/svg"><unclosed></svg>')),
            ]);
            assert.deepStrictEqual(badUtf8.reason, { _tag: 'Malformed', format: 'svg' });
            assert.deepStrictEqual(nonSvg.reason, { _tag: 'Malformed', format: 'svg' });
            assert.deepStrictEqual(zeroBox.reason, { _tag: 'Attribute', name: 'viewBox', value: '0 0 0 24' });
            assert.deepStrictEqual(badPar.reason, { _tag: 'Attribute', name: 'preserveAspectRatio', value: 'bogus' });
            assert.deepStrictEqual(badXml.reason, { _tag: 'Malformed', format: 'svg' });
        }),
    );

    suite.effect('round-trips MasterFile.Name filenames and rejects invalid stems and extensions', () =>
        Effect.gen(function* () {
            const [unsized, sized, hyphenated] = yield* Effect.all([Schema.decodeEffect(MasterFile.Name)('home.svg'), Schema.decodeEffect(MasterFile.Name)('home-16.svg'), Schema.decodeEffect(MasterFile.Name)('arrow-left-24.svg')]);
            assert.strictEqual(unsized.stem, 'home');
            assert.isTrue(Option.isNone(unsized.size));
            assert.strictEqual(sized.stem, 'home');
            assert.strictEqual(Option.getOrThrow(sized.size), 16);
            assert.strictEqual(hyphenated.stem, 'arrow-left');
            assert.strictEqual(Option.getOrThrow(hyphenated.size), 24);
            assert.strictEqual(yield* Schema.encodeEffect(MasterFile.Name)(sized), 'home-16.svg');
            assert.strictEqual(yield* Schema.encodeEffect(MasterFile.Name)(unsized), 'home.svg');

            const [notSvg, emptyStr, emptyStem] = yield* Effect.all([Effect.flip(Schema.decodeUnknownEffect(MasterFile.Name)('home.png')), Effect.flip(Schema.decodeUnknownEffect(MasterFile.Name)('')), Effect.flip(Schema.decodeEffect(MasterFile.Name)('.svg'))]);
            assert.instanceOf(notSvg, Schema.SchemaError);
            assert.instanceOf(emptyStr, Schema.SchemaError);
            assert.instanceOf(emptyStem, Schema.SchemaError);
        }),
    );
});
