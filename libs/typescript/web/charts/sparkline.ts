import type { ChartDefinition, ChartValue } from '@tanstack/charts/types';
import type { Html } from 'effect/ui/html';
import type { ChartContext } from '#/context';
import { compileScene } from '#/scene/compile';
import { Drawing } from '#/scene/draw';

// --- [VALUES] --------------------------------------------------------------------------

const SIDE = 100;

// --- [OPERATIONS] ----------------------------------------------------------------------

const picture = <M, D, X extends ChartValue, Y extends ChartValue>(h: Html.H<M>, definition: ChartDefinition<D, X, Y>, environment: (typeof ChartContext.Environment)['Type'], scope: string) => {
    const { scene, series, marks } = compileScene({ ...definition, guides: false, margin: 0 }, { width: SIDE, height: SIDE }, { ...environment, budget: Infinity });
    return h.svg.attrs({ viewBox: `0 0 ${SIDE} ${SIDE}`, preserveAspectRatio: 'none', 'aria-hidden': 'true' }).children(Drawing.definitions(h, scene, environment.theme, scope), Drawing.layer(h, marks, scope, series));
};

const sparkline = <M, D, X extends ChartValue, Y extends ChartValue>(h: Html.H<M>, { definition, environment, label, id }: { readonly definition: ChartDefinition<D, X, Y>; readonly environment: (typeof ChartContext.Environment)['Type']; readonly label: string; readonly id: string }) =>
    h.span.attrs({ role: 'img', 'aria-label': label, 'data-chart-sparkline': '' }).children(h.lazy(picture<M, D, X, Y>, definition, environment, `${id}-`));

// --- [EXPORTS] -------------------------------------------------------------------------

export { sparkline };
