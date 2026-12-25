import { Array, Number } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const lowest = (values: Float32Array) => values.reduce((low, sample) => (sample < low ? sample : low), Infinity);

const highest = (values: Float32Array) => values.reduce((high, sample) => (sample > high ? sample : high), -Infinity);

const energy = (values: Float32Array) => values.reduce((sum, sample) => sum + (sample ** 2 || 0), 0);

const total = (values: Float32Array) => values.reduce((sum, part) => sum + part, 0);

// --- [TYPES] ---------------------------------------------------------------------------

class Waveform {
    readonly #samples: Float32Array;

    readonly #block: number;

    readonly #parts: { readonly low: Float32Array; readonly high: Float32Array; readonly energy: Float32Array };

    constructor(samples: Float32Array) {
        const block = 2 ** Math.round(Math.log2(Math.max(1, samples.length)) / 2);
        const parts = (fold: (part: Float32Array) => number) => Float32Array.from({ length: Math.ceil(samples.length / block) }, (_, index) => fold(samples.subarray(index * block, (index + 1) * block)));
        this.#samples = samples;
        this.#block = block;
        this.#parts = { low: parts(lowest), high: parts(highest), energy: parts(energy) };
    }

    draw({ width, height, peak = 1, bar = 3, gap = 1, first = 0, end = this.#samples.length }: { readonly width: number; readonly height: number; readonly peak?: number; readonly bar?: number; readonly gap?: number; readonly first?: number; readonly end?: number }) {
        const scale = width / Math.max(1, end - first);
        const block = 2 ** Math.max(0, Math.ceil(Math.log2((bar + gap) / scale)));
        const strokeWidth = (block * scale * bar) / (bar + gap);
        const level = (sample: number) => ((1 - Number.clamp(sample / peak, { minimum: -1, maximum: 1 })) * height) / 2;
        const stroke = (x: number, low: number, high: number) => {
            const halfHeight = Math.max(strokeWidth, level(low) - level(high)) / 2;
            const middle = (level(low) + level(high)) / 2;
            return `M${Number.round(x, 2)} ${Number.round(middle - halfHeight, 2)}V${Number.round(middle + halfHeight, 2)}`;
        };
        const from = Math.floor(first / block);
        const bars = Array.makeBy(Math.ceil(end / block) - from, (offset) => ({ x: ((from + offset + 0.5) * block - first) * scale, ...this.#read((from + offset) * block, block) })).filter(({ low, high }) => low <= high);
        return { peaks: bars.map(({ x, low, high }) => stroke(x, low, high)).join(''), loudness: bars.map(({ x, loudness }) => stroke(x, -loudness, loudness)).join(''), strokeWidth };
    }

    #read(start: number, length: number): { readonly low: number; readonly high: number; readonly loudness: number } {
        const { low, high, energy: energies } = this.#parts;
        const isCoarse = length >= this.#block;
        const unit = isCoarse ? this.#block : 1;
        const blocksOf = (part: Float32Array) => part.subarray(start / unit, (start + length) / unit);
        const samples = this.#samples.subarray(start, start + length);
        const sum = isCoarse ? total(blocksOf(energies)) : energy(samples);
        return { low: lowest(isCoarse ? blocksOf(low) : samples), high: highest(isCoarse ? blocksOf(high) : samples), loudness: Math.sqrt(sum / samples.length) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Waveform };
