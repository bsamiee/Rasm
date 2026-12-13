import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Placeholder } from '@rasm/web-media/placeholder';
import { Array, Schema } from 'effect';
import { rgbaToThumbHash } from 'thumbhash';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(10, 1000);

const decodePlaceholder = Schema.decodeUnknownSync(Placeholder);

const encodePlaceholder = Schema.encodeSync(Placeholder);

// --- [OPERATIONS] ----------------------------------------------------------------------

const rendered = (placeholder: Placeholder) => [placeholder.dataUrl(), placeholder.average(), placeholder.ratio()] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/web-media', () => {
    it('Placeholder decode and thumbhash render across a gallery', async ({ bench, random }) => {
        const source = random.fork('placeholders');
        const placeholders = Array.makeBy(Array.lastNonEmpty(SIZES), () => {
            const width = source.int(32, 100);
            const height = source.int(32, 100);
            const tones = Array.makeBy(6, () => source.int(0, 255));
            return Placeholder.make({
                hash: rgbaToThumbHash(
                    width,
                    height,
                    Uint8ClampedArray.from({ length: width * height * 4 }, (_, offset) => {
                        const channel = offset % 4;
                        const mix = (Math.floor(offset / 4) % width) / width;
                        return channel === 3 ? 255 : Array.getUnsafe(tones, channel) * (1 - mix) + Array.getUnsafe(tones, channel + 3) * mix;
                    }),
                ),
            });
        });
        const rows = Array.map(SIZES, (count) => {
            const gallery = placeholders.slice(0, count);
            const encoded = Array.map(gallery, (placeholder) => encodePlaceholder(placeholder));
            const expected = Array.map(gallery, rendered);
            return [
                BenchmarkCase.sync(bench, `placeholder.dataUrl ${count} placeholders`, {
                    work: () => Array.map(encoded, (input) => rendered(decodePlaceholder(input))),
                    validate: (output) => {
                        assert.deepStrictEqual(output, expected);
                        assert.isTrue(output.every(([url, average, ratio]) => url.startsWith('data:image/png;base64,') && average.startsWith('color(srgb ') && ratio > 0));
                    },
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
