import { assert, it } from '@effect/vitest';
import { ScriptRun } from '@rasm/typography/text/script';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('partitions UAX #24 script runs with paired bracket inheritance and spacing categories', () => {
    const sample = 'Hello (مرحبا) 東京 ภาษาไทย';
    const runs = ScriptRun.of(sample);
    assert.deepStrictEqual(
        runs.map(({ code, spacing, span }) => ({ code, spacing, text: span.slice(sample) })),
        [
            { code: 'Latn', spacing: 'other', text: 'Hello (' },
            { code: 'Arab', spacing: 'cursive', text: 'مرحبا' },
            { code: 'Latn', spacing: 'other', text: ') ' },
            { code: 'Hani', spacing: 'block', text: '東京 ' },
            { code: 'Thai', spacing: 'clustered', text: 'ภาษาไทย' },
        ],
    );
});
