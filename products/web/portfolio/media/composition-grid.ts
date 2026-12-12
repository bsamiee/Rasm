import { Array, Number } from 'effect';
import type { Component } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { MediaFigure } from '#/media/figure';
import { Placement } from '#/model/placement';
import type { Portfolio } from '#/model/portfolio';

// --- [COMPOSITION] ---------------------------------------------------------------------

const CompositionGrid = <Msg>(h: Html.H<Msg>, { composition, active, presentation, renderMedia }: Pick<Component.Props<typeof MediaFigure>, 'active' | 'presentation' | 'renderMedia'> & { readonly composition: (typeof Portfolio.Composition)['Type'] }) => {
    const ratios = Array.map(composition.items, Placement.ratio);
    return h.div
        .class('composition')
        .attrs({ 'data-align': composition.align, 'data-presentation': presentation, 'data-scale': composition.scale, 'data-surface': presentation === 'preview' ? 'panel' : undefined })
        .children(
            h.div
                .class('composition-items')
                .style({ '--ratio-max': `${Array.max(ratios, Number.Order)}`, '--ratio-sum': `${Number.sumAll(ratios)}` })
                .children(
                    composition.items.map((placement, index) =>
                        MediaFigure(h, {
                            key: `${presentation}-${composition.id}-${index}-${placement.asset.id}`,
                            props: { active, placement, presentation, priority: false, renderMedia },
                        }),
                    ),
                ),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CompositionGrid };
