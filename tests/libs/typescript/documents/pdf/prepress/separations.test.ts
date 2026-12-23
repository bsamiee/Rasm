import { assert, describe, it } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { Document } from '@rasm/pdf/document';
import { Separations } from '@rasm/pdf/prepress/separations';
import { Array, Effect } from 'effect';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('ink separations', () => {
    it.effect(
        'measures each plate and the total ink of the tenth page',
        Effect.fnUntraced(function* () {
            const document = yield* Document.open(yield* samplePdf(...Array.makeBy(10, () => ({ width: 100, height: 100 }))));
            const tenth = document.findPage(9);
            tenth.put('Resources', { ColorSpace: { Varnish: ['Separation', 'Varnish', 'DeviceCMYK', { FunctionType: 2, Domain: [0, 1], C0: [0, 0, 0, 0], C1: [0, 0, 1, 0], N: 1 }] } });
            tenth.put('Contents', document.addStream('1 0 0 0 k 0 0 50 100 re f /Varnish cs 0.5 scn 50 0 50 50 re f', {}));
            const bytes = yield* Document.save(document);
            const [blank, inked] = yield* Separations.coverage(bytes, { resolution: 72, limit: 0.6, pages: [9, 1, 9] });
            const [all] = yield* Separations.coverage(bytes, { resolution: 72, limit: 0.4, pages: [9] });
            const solid = { mean: 0.5, peak: 1, area: 0.5 };
            const empty = { mean: 0, peak: 0, area: 0 };
            assertDefined(inked);
            assert.deepStrictEqual([blank?.page, inked.page, blank?.total], [1, 9, empty]);
            assert.deepStrictEqual(inked.plates.slice(0, 4), [
                { plate: { _tag: 'Process', ink: 'Cyan' }, ...solid },
                { plate: { _tag: 'Process', ink: 'Magenta' }, ...empty },
                { plate: { _tag: 'Process', ink: 'Yellow' }, ...empty },
                { plate: { _tag: 'Process', ink: 'Black' }, ...empty },
            ]);
            const [varnish, ...others] = inked.plates.slice(4);
            assert.deepStrictEqual([varnish?.plate, varnish?.area, others], [{ _tag: 'Spot', name: 'Varnish' }, 0.25, []]);
            assert.closeTo(varnish?.peak ?? 0, 0.5, 1 / 255);
            assert.deepStrictEqual([inked.total.area, all?.total.area], [0.5, 0.75]);
        }),
    );

    it.effect.each([
        { name: 'a page the document lacks', options: { resolution: 72, pages: [0, 5] }, expected: 'NoSuchElementError' },
        { name: 'a resolution of zero', options: { resolution: 0 }, expected: 'SchemaError' },
    ] as const)(
        'refuses $name',
        Effect.fnUntraced(function* ({ options, expected }) {
            const { _tag } = yield* Separations.coverage(yield* samplePdf({}), options).pipe(Effect.flip);
            assert.strictEqual(_tag, expected);
        }),
    );
});
