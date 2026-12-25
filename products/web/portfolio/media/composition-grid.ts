import { Array, Number } from 'effect';
import type { Component } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import { PlacementFigure } from '#/media/placement-figure';
import { Placement } from '#/model/placement';
import type { Portfolio } from '#/model/portfolio';

// --- [OPERATIONS] ----------------------------------------------------------------------

const CompositionGrid = <Msg>(
    h: Html.H<Msg>,
    {
        composition,
        active,
        presentation,
        renderMedia,
        viewer,
    }: Pick<Component.Props<typeof PlacementFigure>, 'active' | 'presentation' | 'renderMedia'> & { readonly composition: (typeof Portfolio.Composition)['Type']; readonly viewer?: { readonly open: number | undefined; readonly onOpen: (slot: number) => Msg; readonly onClose: Msg } },
) => {
    const ratios = Array.map(composition.items, Placement.aspectRatio);
    return h.div
        .class('composition')
        .attrs({ 'data-align': composition.align, 'data-presentation': presentation, 'data-scale': composition.scale, 'data-surface': presentation === 'preview' ? 'panel' : undefined })
        .children(
            h.div
                .class('composition-items')
                .style({ '--ratio-max': `${Array.max(ratios, Number.Order)}`, '--ratio-sum': `${Number.sumAll(ratios)}` })
                .children(
                    composition.items.map((placement, slot) =>
                        PlacementFigure(h, {
                            key: `${presentation}-${composition.id}-${slot}-${placement.asset.id}`,
                            props: { active, placement, presentation, ...(renderMedia !== undefined && { renderMedia }), ...(viewer !== undefined && { open: viewer.open === slot }) },
                            onEmit: { RequestedOpen: () => viewer?.onOpen(slot), RequestedClose: () => viewer?.onClose },
                        }),
                    ),
                ),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CompositionGrid };
