import { assert, describe, it } from '@effect/vitest';
import { Separation } from '@rasm/pdf/prepress/separation';
import { Array, Effect } from 'effect';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('ink separations', () => {
    it.effect(
        'renders each chosen page once in page order, and measures its plates and total ink',
        Effect.fnUntraced(function* () {
            const document = yield* samplePdf(...Array.makeBy(3, () => ({ width: 100, height: 100 })));
            yield* document.use('inks', (pdf) => {
                const page = pdf.findPage(2);
                page.put('Resources', { ColorSpace: { Varnish: ['Separation', 'Varnish', 'DeviceCMYK', { FunctionType: 2, Domain: [0, 1], C0: [0, 0, 0, 0], C1: [0, 0, 1, 0], N: 1 }] } });
                page.put('Contents', pdf.addStream('1 0 0 0 k 0 0 50 100 re f /Varnish cs 0.5 scn 50 0 50 50 re f', {}));
            });
            const separations = yield* Separation.render(document, { resolution: 72, pages: [2, 1, 2] });
            const [blank, inked, lenient] = yield* Effect.all([Array.getUnsafe(separations, 0).coverage({ limit: 0.6 }), Array.getUnsafe(separations, 1).coverage({ limit: 0.6 }), Array.getUnsafe(separations, 1).coverage({ limit: 0.4 })]);
            const solid = { mean: 0.5, peak: 1, area: 0.5 };
            const empty = { mean: 0, peak: 0, area: 0 };
            assert.deepStrictEqual([separations.map(({ page }) => page), blank.total], [[1, 2], empty]);
            assert.deepStrictEqual(inked.plates.slice(0, 4), [
                { plate: { _tag: 'Process', ink: 'Cyan' }, ...solid },
                { plate: { _tag: 'Process', ink: 'Magenta' }, ...empty },
                { plate: { _tag: 'Process', ink: 'Yellow' }, ...empty },
                { plate: { _tag: 'Process', ink: 'Black' }, ...empty },
            ]);
            const [varnish, ...others] = inked.plates.slice(4);
            assert.deepStrictEqual([varnish?.plate, varnish?.area, others], [{ _tag: 'Spot', name: 'Varnish' }, 0.25, []]);
            assert.closeTo(varnish?.peak ?? 0, 0.5, 1 / 255);
            assert.deepStrictEqual([inked.total.area, lenient.total.area], [0.5, 0.75]);
        }),
    );

    it.effect(
        'refuses a page the document lacks',
        Effect.fnUntraced(function* () {
            const { reason } = yield* Effect.flip(Separation.render(yield* samplePdf({}), { resolution: 72, pages: [0, 5] }));
            assert.deepStrictEqual(reason, { _tag: 'Missing' });
        }),
    );
});
