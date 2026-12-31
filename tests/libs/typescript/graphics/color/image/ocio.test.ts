import { execFileSync } from 'node:child_process';
import { mkdtempDisposableSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { assert, describe, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { Lut } from '@rasm/color/image/lut';
import { Ocio } from '@rasm/color/image/ocio';
import { spaces } from 'colorjs.io/fn';
import { Array, Record, Result, Schema } from 'effect';
import { deviations } from '#/deviations';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeQuestion = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const decodeAnswer = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Struct({ error: Schema.String, samples: Schema.Array(Schema.Array(Schema.Finite)) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const SAMPLES = [
    [0.2, 0.5, 0.8],
    [0.9, 0.1, 0.4],
    [0.05, 0.05, 0.05],
] as const;

const halfGreen = ({ space, coords: [red, green, blue] }: Color) => Color.of(space, [red, (green ?? 0) / 2, blue]);
const mixed = ({ space, coords: [red, green, blue] }: Color) => Color.of(space, [0.8 * (red ?? 0) + 0.2 * (green ?? 0), green, 0.7 * (blue ?? 0) + 0.3 * (red ?? 0)]);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Ocio, () => {
    it.each([
        { name: 'a curve per channel in a space it expresses itself', transform: halfGreen, input: spaces.sRGB_Linear, output: spaces.sRGB_Linear, reference: 'aces2065-1', space: 'Linear Rec.709 (sRGB)' },
        { name: 'a cube in a space it needs cubes to and from', transform: mixed, input: spaces.sRGB, output: spaces.sRGB, reference: 'xyz-d65', space: 'sRGB' },
        { name: 'a cube from one such space to another', transform: mixed, input: spaces.sRGB, output: spaces.P3, reference: 'aces2065-1', space: 'sRGB' },
    ] as const)('lets OpenColorIO apply $name as the lattice does', ({ transform, input, output, reference, space }) => {
        const lut = Result.getOrThrow(Lut.of(transform, { input, output }));
        const { yaml, files } = Result.getOrThrow(Ocio.fromLooks({ looks: { Graded: lut }, reference }));
        using folder = mkdtempDisposableSync(join(tmpdir(), 'ocio-'));
        const config = join(folder.path, 'config.ocio');
        Record.toEntries({ ...files, 'config.ocio': yaml }).forEach(([path, text]) => {
            writeFileSync(join(folder.path, path), text);
        });
        const { error, samples } = decodeAnswer(execFileSync('uv', ['run', '--quiet', '--no-config', '--locked', '--script', join(import.meta.dirname, 'ocio_look.py')], { input: encodeQuestion({ config, look: 'Graded', space, samples: SAMPLES }), encoding: 'utf-8' }));
        const expected = SAMPLES.map((sample) => lut.apply(Color.of(input, sample)).to(input).coords);
        assert.strictEqual(error, '');
        assert.deepStrictEqual(
            Array.zipWith(samples, expected, (sample, expectedSample) => deviations(sample, expectedSample, 1e-3)),
            [[], [], []],
        );
    });

    it('refuses a look without a name', () => {
        const error = Result.flatMap(Lut.of(halfGreen, { input: spaces.sRGB, output: spaces.sRGB }), (unnamed) => Ocio.fromLooks({ looks: { '': unnamed } })).pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual([error.reason._tag, error.subject], ['Domain', 'looks']);
    });
});
