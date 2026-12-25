import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { IconFamily } from '@rasm/iconography/family';
import { Master } from '@rasm/iconography/source/master';
import { Effect, FileSystem, Option, Path, Record } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const svgOf = (width: number, paint = 'currentColor') => `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${width} ${width}" fill="${paint}"><rect width="${width}" height="${width}"/></svg>`;
const drawings = Effect.all([Master.parse(svgOf(16)), Master.parse(svgOf(24)), Master.parse(svgOf(32))]);

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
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
        assert.strictEqual(IconFamily.of(large, small, medium).select(target).size.width, width);
    }),
);

it.effect(
    'refuses drawings out of order',
    Effect.fnUntraced(function* () {
        const [small, , large] = yield* drawings;
        assert.deepStrictEqual([Option.isSome(IconFamily.makeOption({ masters: [small, large] })), Option.isSome(IconFamily.makeOption({ masters: [large, small] }))], [true, false]);
    }),
);

it.layer(layer)('IconFamily', (suite) => {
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

            const { masters } = yield* IconFamily.fromDirectory(directory, 'icon+1');
            assert.deepStrictEqual(
                masters.map(({ size: { width }, sourcePath }) => ({ width, sourcePath })),
                [
                    { width: 16, sourcePath: Option.some(path.join(directory, 'icon+1-16.svg')) },
                    { width: 24, sourcePath: Option.some(path.join(directory, 'icon+1.svg')) },
                ],
            );
            assert.deepStrictEqual((yield* Effect.flip(IconFamily.fromDirectory(directory, 'icon'))).reason, { _tag: 'Missing', names: ['icon'] });
        }),
    );

    suite.effect(
        'loads a folder as one icon per stem, each drawing audited against the size its file names',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const directory = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(path.join(directory, 'home.svg'), svgOf(24));
            yield* fs.writeFileString(path.join(directory, 'star.svg'), svgOf(24));
            yield* fs.writeFileString(path.join(directory, 'star-16.svg'), svgOf(20));

            const findingsOf = Record.map(({ masters }: IconFamily) => masters.map(({ findings }) => findings));
            assert.deepStrictEqual(findingsOf(yield* IconFamily.library(directory)), { home: [[]], star: [[Master.Finding.cases.OpticalSize.make({ expected: 16, received: 20 })], []] });
            assert.deepStrictEqual(Record.keys(yield* IconFamily.library(directory, ['home'])), ['home']);
            assert.deepStrictEqual((yield* Effect.flip(IconFamily.library(directory, ['home', 'ghost', 'wraith']))).reason, { _tag: 'Missing', names: ['ghost', 'wraith'] });
        }),
    );
});
