import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Catalog } from '@rasm/iconography/catalog';
import { Icon } from '@rasm/iconography/icon';
import { Master } from '@rasm/iconography/source/master';
import { Effect, FileSystem, Layer, Option, Path, Record } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_LAYER = Layer.merge(layer, Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const sizedSvg = (width: number, paint = 'currentColor') => `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${width} ${width}" fill="${paint}"><rect width="${width}" height="${width}"/></svg>`;

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(BASE_LAYER)('Icon & Catalog', (suite) => {
    suite.effect('sorts optical sizes canonically and selects by integer-scale fit then largest fitting width', () =>
        Effect.gen(function* () {
            const [m16, m24, m32] = yield* Effect.all([Master.parse(sizedSvg(16)), Master.parse(sizedSvg(24)), Master.parse(sizedSvg(32))]);
            const icon = Icon.of(m32, m16, m24);
            assert.deepStrictEqual(
                icon.masters.map(({ size: { width } }) => width),
                [16, 24, 32],
            );
            assert.strictEqual(icon.smallest.size.width, 16);
            assert.strictEqual(icon.largest.size.width, 32);
            assert.strictEqual(icon.select().size.width, 32);
            assert.strictEqual(icon.select(12).size.width, 16);
            assert.strictEqual(icon.select(16).size.width, 16);
            assert.strictEqual(icon.select(20).size.width, 16);
            assert.strictEqual(icon.select(24).size.width, 24);
            assert.strictEqual(icon.select(32).size.width, 32);
            assert.strictEqual(icon.select(48).size.width, 24);
            assert.strictEqual(icon.select(50).size.width, 24);
            assert.strictEqual(icon.select(64).size.width, 32);
        }),
    );

    suite.effect('loads icons from directory honoring symlinks, ignoring subdirectories, and rejecting missing stems', () =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const dir = yield* fs.makeTempDirectoryScoped();
            const mainPath = path.join(dir, 'icon+1.svg');
            const targetPath = path.join(dir, 'linked-source.svg');
            const linkPath = path.join(dir, 'icon+1-16.svg');
            const danglingLink = path.join(dir, 'icon+1-48.svg');
            yield* fs.writeFileString(mainPath, sizedSvg(24));
            yield* fs.writeFileString(targetPath, sizedSvg(16));
            yield* fs.symlink(targetPath, linkPath);
            yield* fs.symlink(path.join(dir, 'missing-target.svg'), danglingLink);
            yield* fs.makeDirectory(path.join(dir, 'icon+1-32.svg'));

            const loaded = yield* Icon.fromDirectory(dir, 'icon+1');
            assert.deepStrictEqual(
                loaded.masters.map(({ size: { width }, sourcePath }) => [width, Option.getOrThrow(sourcePath)]),
                [
                    [16, linkPath],
                    [24, mainPath],
                ],
            );

            const missingStem = yield* Effect.flip(Icon.fromDirectory(dir, 'missing'));
            assert.deepStrictEqual(missingStem.reason, { _tag: 'Missing', names: ['missing'] });
        }),
    );

    suite.effect('builds Catalog from directory, flags icons with audit findings, and emits sprites with Missing guard', () =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const dir = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(path.join(dir, 'clean-16.svg'), sizedSvg(16));
            yield* fs.writeFileString(path.join(dir, 'clean-24.svg'), sizedSvg(24));
            yield* fs.writeFileString(path.join(dir, 'dirty.svg'), sizedSvg(24, '#ff0000'));

            const catalog = yield* Catalog.fromDirectory(dir);
            assert.deepStrictEqual(catalog.names(), ['clean', 'dirty']);
            assert.strictEqual(Option.getOrThrow(catalog.resolve('clean', 16)).size.width, 16);
            assert.strictEqual(Option.getOrThrow(catalog.resolve('clean', 24)).size.width, 24);
            assert.isTrue(Option.isNone(catalog.resolve('unknown')));

            const flagged = catalog.flagged();
            assert.deepStrictEqual(Record.keys(flagged), ['dirty']);
            assert.deepStrictEqual(
                Option.getOrThrow(Record.get(flagged, 'dirty')).map(({ sourcePath, findings }) => [Option.getOrThrow(sourcePath), findings]),
                [[path.join(dir, 'dirty.svg'), [Master.Finding.cases.FixedColor.make({ attribute: 'fill', value: '#ff0000' })]]],
            );

            const sprite = yield* catalog.sprite({ names: ['clean'], prefix: 'ico-', targetWidth: 16 });
            assert.strictEqual(Option.getOrThrow(Record.get(sprite.symbols, 'clean')).href, '#ico-clean');
            assert.deepStrictEqual(Option.getOrThrow(Record.get(sprite.symbols, 'clean')).viewBox, [0, 0, 16, 16]);

            const missing = yield* Effect.flip(catalog.sprite({ names: ['clean', 'ghost'] }));
            assert.deepStrictEqual(missing.reason, { _tag: 'Missing', names: ['ghost'] });
        }),
    );
});
