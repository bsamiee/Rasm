import { Array, Number } from 'effect';
import type { Html } from 'effect/ui/html';
import { MediaFigure } from '#/media/media-figure';
import { type Composition, Placement } from '#/model/placement';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CompositionGrid = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly composition: Composition;
        readonly active: boolean;
        readonly presentation: 'expandable' | 'full' | 'preview' | 'thumbnail';
        readonly renderMedia: boolean;
    },
) => {
    const { composition, active, presentation, renderMedia } = options;
    const [first, second] = composition.items;
    const ratios = Array.map(composition.items, Placement.ratio);
    return h.div
        .class('composition')
        .attrs({ 'data-align': composition.align, 'data-presentation': presentation, 'data-scale': composition.scale })
        .children(
            h.div
                .class('composition-items')
                .style({ '--ratio-max': `${Array.max(ratios, Number.Order)}`, '--ratio-sum': `${Number.sumAll(ratios)}` })
                .children(
                    MediaFigure(h, {
                        key: `${presentation}-${composition.id}-0-${first.asset.id}`,
                        props: { active, placement: first, presentation, priority: false, renderMedia },
                    }),
                    second === undefined
                        ? undefined
                        : MediaFigure(h, {
                              key: `${presentation}-${composition.id}-1-${second.asset.id}`,
                              props: { active, placement: second, presentation, priority: false, renderMedia },
                          }),
                ),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CompositionGrid };
