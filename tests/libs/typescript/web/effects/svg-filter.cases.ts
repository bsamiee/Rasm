import { SvgFilter } from '@rasm/web-effects/svg-filter';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Dots = Html.component({ name: 'SvgFilter', props: Schema.Struct({ filter: SvgFilter, gap: Schema.Finite }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const dot = h.i.style({ inlineSize: '60px', blockSize: '60px', borderRadius: '50%', background: 'var(--color-accent-fill)' });
        return h.section.children(h.props.filter.view(h, 'shaped'), h.p.style({ display: 'flex', gap: `${h.props.gap}px`, padding: '40px', margin: '0', filter: 'url(#shaped)' }).children(dot, dot));
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SvgFilterCases = Case.make(Dots, {
    unchanged: { props: { filter: SvgFilter.make({}), gap: 8 } },
    joined: { props: { filter: SvgFilter.make({ blur: 10, alpha: { gain: 18, bias: -7 } }), gap: 8 } },
    haloed: { props: { filter: SvgFilter.make({ blur: 14, saturation: 3, combine: { _tag: 'Behind' }, bleed: 0.5 }), gap: 40 } },
    outlined: { props: { filter: SvgFilter.make({ morphologyRadius: 6, combine: { _tag: 'Around' }, bleed: 0.2 }), gap: 40 } },
    displaced: { props: { filter: SvgFilter.make({ input: { _tag: 'Turbulence', frequency: { x: 0.02, y: 0.06 }, octaves: 2 }, combine: { _tag: 'Displace', distance: 24 } }), gap: 20 } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SvgFilterCases };
