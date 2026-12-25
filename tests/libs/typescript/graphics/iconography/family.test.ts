import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { IconFamily } from '@rasm/iconography/family';
import { Master } from '@rasm/iconography/source/master';
import { Effect, FileSystem, Option, Path, Record, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const svgOf = (width: number, paint = 'currentColor') => `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${width} ${width}" fill="${paint}"><rect width="${width}" height="${width}"/></svg>`;
const [small, medium, large] = Result.getOrThrow(Result.all([Master.parse(svgOf(16)), Master.parse(svgOf(24)), Master.parse(svgOf(32))]));

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { target: 12, width: 16, reason: 'the smallest, as none fits' },
    { target: 16, width: 16, reason: 'the exact size' },
    { target: 20, width: 16, reason: 'the largest that fits' },
    { target: 48, width: 24, reason: 'the largest that doubles to the target, 16 tripling to it' },
    { target: 50, width: 24, reason: 'the one whose whole multiple comes closest' },
    { target: 64, width: 32, reason: 'the largest of those that multiply to the target' },
    { target: undefined, width: 32, reason: 'the largest without a target' },
])('draws $target pixels from the $width pixel master, $reason', ({ target, width }) => {
    assert.strictEqual(IconFamily.of(large, small, medium).select(target).size.width, width);
});

it('refuses drawings out of order', () => {
    assert.deepStrictEqual([Option.isSome(IconFamily.makeOption({ masters: [small, large] })), Option.isSome(IconFamily.makeOption({ masters: [large, small] }))], [true, false]);
});

it.prop('writes the name load finds a drawing by, and reads its stem and size back', { name: IconFamily.FileName }, ({ name }) => {
    const written = Option.match(name.size, { onNone: () => `${name.stem}.svg`, onSome: (size) => `${name.stem}-${size}.svg` });
    assert.deepStrictEqual([Schema.encodeSync(IconFamily.FileName)(name), Schema.decodeUnknownSync(IconFamily.FileName)(written)], [written, name]);
});

it.layer(layer)('IconFamily', (suite) => {
    suite.effect(
        'loads every optical size beside a drawing through links, past dangling links and folders of their name',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const directory = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(path.join(directory, 'icon+1.svg'), svgOf(24));
            yield* fs.writeFileString(path.join(directory, 'source.svg'), svgOf(16));
            yield* fs.symlink(path.join(directory, 'source.svg'), path.join(directory, 'icon+1-16.svg'));
            yield* fs.symlink(path.join(directory, 'absent.svg'), path.join(directory, 'icon+1-48.svg'));
            yield* fs.makeDirectory(path.join(directory, 'icon+1-32.svg'));

            const { masters } = yield* IconFamily.load(path.join(directory, 'icon+1.svg'));
            assert.deepStrictEqual(
                masters.map(({ size: { width }, sourcePath }) => ({ width, sourcePath })),
                [
                    { width: 16, sourcePath: Option.some(path.join(directory, 'icon+1-16.svg')) },
                    { width: 24, sourcePath: Option.some(path.join(directory, 'icon+1.svg')) },
                ],
            );
            assert.deepStrictEqual((yield* Effect.flip(IconFamily.load(path.join(directory, 'icon.svg')))).reason, { _tag: 'Missing', names: ['icon'] });
            const unnamed = path.join(directory, '-16.svg');
            assert.deepStrictEqual((yield* Effect.flip(IconFamily.load(unnamed))).reason, { _tag: 'Attribute', name: 'file', value: unnamed });
        }),
    );

    suite.effect(
        'reads a size alone after the last hyphen of a file name, and passes files that name no drawing',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const directory = yield* fs.makeTempDirectoryScoped();
            yield* Effect.forEach(['home.svg', 'home-16.svg', 'arrow-1-24.svg', 'home-0.svg', 'home-x.svg', 'home.png', '.svg', '-16.svg'], (name) => fs.writeFileString(path.join(directory, name), svgOf(24)));
            assert.deepStrictEqual(
                Record.map(yield* IconFamily.loadLibrary(directory), ({ masters }) => new Set(masters.map(({ opticalSize }) => Option.getOrUndefined(opticalSize)))),
                { home: new Set([16, undefined]), 'arrow-1': new Set([24]), 'home-0': new Set([undefined]), 'home-x': new Set([undefined]) },
            );
        }),
    );

    suite.effect(
        'loads a folder as one icon per stem, each drawing verified against the size its file names',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const directory = yield* fs.makeTempDirectoryScoped();
            yield* fs.writeFileString(path.join(directory, 'home.svg'), svgOf(24));
            yield* fs.writeFileString(path.join(directory, 'star.svg'), svgOf(24));
            yield* fs.writeFileString(path.join(directory, 'star-16.svg'), svgOf(20));

            const findingsOf = Record.map(({ masters }: IconFamily) => masters.map(({ findings }) => findings));
            assert.deepStrictEqual(findingsOf(yield* IconFamily.loadLibrary(directory)), { home: [[]], star: [[Master.Finding.cases.OpticalSize.make({ expected: 16, received: 20 })], []] });
            assert.deepStrictEqual(Record.keys(yield* IconFamily.loadLibrary(directory, ['home'])), ['home']);
            assert.deepStrictEqual((yield* Effect.flip(IconFamily.loadLibrary(directory, ['home', 'ghost', 'wraith']))).reason, { _tag: 'Missing', names: ['ghost', 'wraith'] });
        }),
    );
});
