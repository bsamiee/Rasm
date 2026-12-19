import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Catalog } from '@rasm/iconography/catalog';
import { Icon } from '@rasm/iconography/icon';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSymbol } from '@rasm/iconography/sprite/symbol';
import { Effect, FileSystem, Layer, Option, Path, Record } from 'effect';
import { Digest } from 'effect/crypto';

// --- [OPERATIONS] ----------------------------------------------------------------------

const svgOf = (width: number, paint = 'currentColor') => `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${width} ${width}" fill="${paint}"><rect width="${width}" height="${width}"/></svg>`;
const drawings = Effect.all([Master.parse(svgOf(16)), Master.parse(svgOf(24)), Master.parse(svgOf(32))]);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.merge(layer, Digest.layerWebCrypto))('Catalog', (suite) => {
    suite.effect(
        'holds the drawings of an icon from smallest to largest and refuses them out of order',
        Effect.fnUntraced(function* () {
            const [small, medium, large] = yield* drawings;
            assert.deepStrictEqual(Icon.of(large, small, medium).masters, [small, medium, large]);
            assert.deepStrictEqual(Icon.makeOption({ masters: [large, small] }), Option.none());
        }),
    );

    suite.effect.each([
        { target: 12, width: 16, reason: 'the smallest, as none fits' },
        { target: 16, width: 16, reason: 'the exact size' },
        { target: 20, width: 16, reason: 'the largest that fits' },
        { target: 48, width: 24, reason: 'the largest that doubles to the target, 16 tripling to it' },
        { target: 50, width: 24, reason: 'the one whose whole multiple comes closest' },
        { target: 64, width: 32, reason: 'the largest of those that multiply to the target' },
        { target: undefined, width: 32, reason: 'the largest without a target' },
    ])(
        'draws $target pixels from the $width pixel master, $reason',
        Effect.fnUntraced(function* ({ target, width }) {
            const [small, medium, large] = yield* drawings;
            const icon = Icon.of(large, small, medium);
            assert.strictEqual(icon.select(target).size.width, width);
        }),
    );

    suite.effect(
        'loads the drawings of one stem through links, past dangling links and folders of their name',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const directory = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(path.join(directory, 'icon+1.svg'), svgOf(24));
            yield* fs.writeFileString(path.join(directory, 'source.svg'), svgOf(16));
            yield* fs.symlink(path.join(directory, 'source.svg'), path.join(directory, 'icon+1-16.svg'));
            yield* fs.symlink(path.join(directory, 'absent.svg'), path.join(directory, 'icon+1-48.svg'));
            yield* fs.makeDirectory(path.join(directory, 'icon+1-32.svg'));

            const { masters } = yield* Icon.fromDirectory(directory, 'icon+1');
            assert.deepStrictEqual(
                masters.map(({ size: { width }, sourcePath }) => ({ width, sourcePath })),
                [
                    { width: 16, sourcePath: Option.some(path.join(directory, 'icon+1-16.svg')) },
                    { width: 24, sourcePath: Option.some(path.join(directory, 'icon+1.svg')) },
                ],
            );
            assert.deepStrictEqual((yield* Effect.flip(Icon.fromDirectory(directory, 'icon'))).reason, { _tag: 'Missing', names: ['icon'] });
        }),
    );

    suite.effect(
        'flags the icons of a folder whose drawings hold findings',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const directory = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(path.join(directory, 'clean.svg'), svgOf(24));
            yield* fs.writeFileString(path.join(directory, 'dirty.svg'), svgOf(24));
            yield* fs.writeFileString(path.join(directory, 'dirty-16.svg'), svgOf(16, '#ff0000'));

            const catalog = yield* Catalog.fromDirectory(directory);
            assert.deepStrictEqual(catalog.names(), ['clean', 'dirty']);
            assert.deepStrictEqual(
                Record.map(catalog.flagged(), (masters) => masters.map(({ sourcePath }) => sourcePath)),
                { dirty: [Option.some(path.join(directory, 'dirty-16.svg'))] },
            );
        }),
    );

    suite.effect(
        'builds a sprite of the named icons at one target width',
        Effect.fnUntraced(function* () {
            const [small, large] = yield* Effect.all([Master.parse(svgOf(16)), Master.parse(svgOf(24))]);
            const catalog = Catalog.make({ icons: { home: Icon.of(small, large), star: Icon.of(large) } });
            const { symbols } = yield* catalog.sprite({ names: ['home', 'home'], prefix: 'ico-', targetWidth: 16 });
            assert.deepStrictEqual(symbols, { home: SpriteSymbol.make({ id: 'ico-home', viewBox: [0, 0, 16, 16] }) });
            assert.deepStrictEqual((yield* Effect.flip(catalog.sprite({ names: ['home', 'ghost'] }))).reason, { _tag: 'Missing', names: ['ghost'] });
        }),
    );
});
