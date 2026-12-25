import { Alt } from '@rasm/web-media/view/alt';
import { Comparison } from '@rasm/web-media/view/comparison';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const drawn = (label: string, fill: string, width: number) => {
    const src = `data:image/svg+xml,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="200"><rect width="100%" height="100%" fill="${fill}"/></svg>`)}`;
    return { label, still: { image: { mime: 'image/svg+xml' as const, width, height: 200 }, src, sources: [], alt: Alt.cases.Described.make({ text: `${label} facade` }) } };
};

const before = drawn('Original', 'rgb(0 128 128)', 400);

const after = drawn('Edited', 'rgb(255 160 0)', 300);

const props = { label: 'Facade before and after', before, after, sizes: '400px', priority: 'visible' } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const ComparisonCases = Case.make(Comparison, {
    split: { props },
    uneven: { props: { ...props, start: 75 } },
    blend: { props: { ...props, mode: 'blend' } },
    blink: { props: { ...props, mode: 'blink' } },
    failed: { props: { ...props, after: { ...after, still: { ...after.still, src: 'data:image/png;base64,AAAA' } } } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ComparisonCases };
