import { Corpus } from '@rasm/quran/corpus';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Function, Number, Option } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(Array.of(2), Array.range(1, 114));

const SEPARATOR = '\n';

const COLUMNS = { ayahs: { surah: 'surah', number: 'ayah', text: 'text' }, surahs: { number: 'surah', name: 'name' } };

const HAFS = Corpus.decode(Corpus.Source.cases.Mushaf.make({ json: Option.none() }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const quoted = (field: string) => `"${field.replaceAll('"', '""')}"`;

const outline = (surahs: Corpus['surahs']) => Array.map(surahs, ({ number, ayahs }) => [number, Array.map(ayahs, (ayah) => [ayah.number, ayah.text] as const)] as const);

const chosen = (corpus: Corpus, numbers: readonly number[]) => {
    const wanted = new Set(numbers);
    const surahs = Array.filter(corpus.surahs, ({ number }) => wanted.has(number));
    return { surahs, count: Number.sumAll(Array.map(surahs, ({ ayahs }) => ayahs.length)) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/quran', () => {
    it('Corpus.decode of Hafs-counted CSV rows', async ({ bench }) => {
        const hafs = await Effect.runPromise(HAFS);
        const rows = Array.map(SIZES, (numbers) => {
            const { surahs, count } = chosen(hafs, numbers);
            const source = Corpus.Source.cases.Csv.make({
                columns: COLUMNS,
                riwayah: Option.some('Hafs'),
                surahs: Array.join([`${COLUMNS.surahs.number},${COLUMNS.surahs.name}`, ...Array.map(surahs, ({ number, names }) => `${number},${quoted(Array.headNonEmpty(names))}`)], SEPARATOR),
                ayahs: Array.join([`${COLUMNS.ayahs.surah},${COLUMNS.ayahs.number},${COLUMNS.ayahs.text}`, ...Array.flatMap(surahs, ({ number, ayahs }) => Array.map(ayahs, (ayah) => `${number},${ayah.number},${quoted(ayah.text)}`))], SEPARATOR),
            });
            return [
                BenchmarkCase.async(bench, `corpus.decode ${count} ayahs`, {
                    work: () => Effect.runPromise(Corpus.decode(source)),
                    validate: (corpus) => assert.deepStrictEqual(outline(corpus.surahs), outline(surahs)),
                    fingerprint: (corpus) => outline(corpus.surahs),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('Corpus.text selection render with basmalah and ayah marks', async ({ bench }) => {
        const hafs = await Effect.runPromise(HAFS);
        const options = { separator: SEPARATOR, digits: Option.none(), covers: () => Effect.succeed(Function.constTrue) };
        const rows = Array.map(SIZES, (numbers) => {
            const { surahs, count } = chosen(hafs, numbers);
            const selections = Array.map(numbers, (surah) => Corpus.Selection.cases.Surah.make({ surah: `${surah}`, from: Option.none(), to: Option.none() }));
            const expected = Array.flatMap(surahs, ({ ayahs }) => Array.flatMap(ayahs, (ayah) => [...Option.toArray(ayah.basmalah), `${ayah.text}\u{A0}${ayah.marks(Option.none())[0]}`]))
                .map((line) => `${line}${SEPARATOR}`)
                .join('');
            return [
                BenchmarkCase.sync(bench, `corpus.text ${count} ayahs`, {
                    work: () => Effect.runSync(Effect.forEach(selections, (selection) => hafs.text(selection, options))).join(''),
                    validate: (text) => assert.strictEqual(text, expected),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
