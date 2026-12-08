import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { Catalog } from '@rasm/iconography/source/catalog';
import { Icon } from '@rasm/iconography/source/icon';
import { Master } from '@rasm/iconography/source/master';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, FileSystem, Layer, Option, Path } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIMPLE_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><title>Star</title><path class="accent" d="M0 0h24v24H0z"/></svg>';

// --- [OPERATIONS] ----------------------------------------------------------------------

const sizedSvg = (width: number, height = width) => `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${String(width)} ${String(height)}" fill="currentColor"><rect width="${String(width)}" height="${String(height)}"/></svg>`;

// --- [TESTS] ---------------------------------------------------------------------------

describe('Master & Icon', () => {
    it.live(
        'parses, audits exact SVG events, normalizes to currentColor, emits CSS masks, and resolves directory icons with sourcePath',
        Effect.fnUntraced(
            function* () {
                const [master, physical, dirty] = yield* Effect.all([
                    Master.parse(`\uFEFF${SIMPLE_SVG}`, { sourcePath: Option.some('star.svg') }),
                    Master.parse('<svg xmlns="http://www.w3.org/2000/svg" width="1in" height="72pt" viewBox="-10 -5 20 20"><rect x="-5" y="-5" width="10" height="10"/></svg>'),
                    Master.parse(
                        [
                            '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="32" height="16">',
                            '<script>alert(1)</script>',
                            '<a xlink:href="javascript:void(0)" onclick="boom()"><rect only="1" fill="#ff0000" style="stroke: #00ff00 !important"/></a>',
                            '<rect class="accent" fill="#339af0"/>',
                            '<image href="https://example.com/a.png"/>',
                            '<image href="data:image/png;base64,AA=="/>',
                            '</svg>',
                        ].join(''),
                    ),
                ]);
                assert.deepStrictEqual(master.viewBox, Box.make({ x: 0, y: 0, width: 24, height: 24 }));
                assert.deepStrictEqual(physical.size, { width: 96, height: 96 });
                assert.deepStrictEqual(physical.viewBox, Box.make({ x: -10, y: -5, width: 20, height: 20 }));
                assert.deepStrictEqual(master.classes, ['accent']);
                assert.strictEqual(Option.getOrUndefined(master.title), 'Star');
                assert.strictEqual(master.usesCurrentColor, true);

                const dataUri = master.toDataUri();
                assert.strictEqual(decodeURIComponent(dataUri.slice('data:image/svg+xml,'.length)), SIMPLE_SVG);
                assert.strictEqual(master.toCssUrl(), `url("${dataUri}")`);
                assert.strictEqual(master.toCssMask(), `mask: url("${dataUri}") center / contain no-repeat`);

                assert.deepStrictEqual(dirty.findings, [
                    Master.Finding.cases.MissingViewBox.make({}),
                    Master.Finding.cases.NonSquare.make({ width: 32, height: 16 }),
                    Master.Finding.cases.ScriptElement.make({}),
                    Master.Finding.cases.ExecutableUrl.make({ scheme: 'javascript' }),
                    Master.Finding.cases.EventHandler.make({ attribute: 'onclick' }),
                    Master.Finding.cases.FixedColor.make({ attribute: 'fill', value: '#ff0000' }),
                    Master.Finding.cases.FixedColor.make({ attribute: 'stroke', value: '#00ff00' }),
                    Master.Finding.cases.ExternalImage.make({ href: 'https://example.com/a.png' }),
                ]);

                const normalized = yield* dirty.normalize();
                assert.strictEqual(normalized.usesCurrentColor, true);
                assert.deepStrictEqual(normalized.classes, ['accent']);
                assert.deepStrictEqual(
                    normalized.findings.map(({ _tag }) => _tag),
                    ['NonSquare', 'ExternalImage'],
                );
                assert.strictEqual(normalized.source.includes('#339af0'), true);
                assert.strictEqual(normalized.source.includes('#ff0000') || normalized.source.includes('#00ff00'), false);

                const [malformed, trailingJunk, badBox] = yield* Effect.all([
                    Effect.flip(Master.parse('<svg><broken></svg>', { sourcePath: Option.some('broken.svg') })),
                    Effect.flip(Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"/></svg>', { sourcePath: Option.some('trailing.svg') })),
                    Effect.flip(Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 -1 24"/>', { sourcePath: Option.some('neg.svg') })),
                ]);
                assert.deepStrictEqual([malformed.reason._tag, trailingJunk.reason._tag, badBox.reason._tag], ['Malformed', 'Malformed', 'Attribute']);

                const [m12, m16, m24] = yield* Effect.all([Master.parse(sizedSvg(12)), Master.parse(sizedSvg(16)), Master.parse(sizedSvg(24))]);
                const icon = Icon.of(m24, m12, m16);
                assert.deepStrictEqual([icon.select(40).size.width, icon.select(48).size.width, icon.select(8).size.width, icon.select(Number.POSITIVE_INFINITY).size.width], [12, 24, 12, 24]);

                const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                const dir = yield* fs.makeTempDirectoryScoped();
                const mainPath = path.join(dir, 'icon+1.svg');
                const target = path.join(dir, 'linked-source.svg');
                const linkPath = path.join(dir, 'icon+1-16.svg');
                yield* fs.writeFileString(mainPath, sizedSvg(24));
                yield* fs.writeFileString(target, sizedSvg(16));
                yield* fs.symlink(target, linkPath);
                yield* fs.makeDirectory(path.join(dir, 'icon+1-32.svg'));
                const loaded = yield* Icon.fromDirectory(dir, 'icon+1');
                assert.deepStrictEqual(
                    loaded.masters.map(({ size: { width }, sourcePath }) => [width, Option.getOrUndefined(sourcePath)]),
                    [
                        [16, linkPath],
                        [24, mainPath],
                    ],
                );
                const badStem = yield* Effect.flip(Icon.fromDirectory(dir, '../escape'));
                assert.strictEqual(badStem.reason._tag, 'Missing');
                const catalog = yield* Catalog.fromDirectory(dir);
                assert.deepStrictEqual(catalog.names(), ['icon+1', 'linked-source']);
                const catalogSprite = yield* catalog.sprite({ names: ['linked-source'], prefix: 'cat-' });
                assert.strictEqual(catalogSprite.symbols['linked-source']?.href, '#cat-linked-source');
            },
            Effect.provide(Layer.merge(layer, Digest.layerWebCrypto)),
        ),
    );
});
