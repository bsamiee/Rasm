import type { ChartDefinition, ChartValue } from '@tanstack/charts/types';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { ChartProvider } from '#/provider';
import { compileScene } from '#/scene/compile';
import { Drawing } from '#/scene/drawing';

// --- [VALUES] --------------------------------------------------------------------------

const VIEW_BOX_SIZE = 100;

// --- [OPERATIONS] ----------------------------------------------------------------------

const sparkline = <Data extends object, D, X extends ChartValue, Y extends ChartValue>({ name, data, definition }: { readonly name: string; readonly data: Schema.Codec<Data, unknown>; readonly definition: (data: Data, environment: (typeof ChartProvider.Environment)['Type']) => ChartDefinition<D, X, Y> }) => {
    const drawScene = <M>(h: Html.H<M>, rows: Data, environment: (typeof ChartProvider.Environment)['Type'], scope: string) => {
        const { scene, series, marks } = compileScene({ ...definition(rows, environment), guides: false, margin: 0 }, { width: VIEW_BOX_SIZE, height: VIEW_BOX_SIZE }, { ...environment, markBudget: Number.POSITIVE_INFINITY });
        return h.svg.attrs({ viewBox: `0 0 ${VIEW_BOX_SIZE} ${VIEW_BOX_SIZE}`, preserveAspectRatio: 'none', 'aria-hidden': 'true' }).children(Drawing.definitions(h, scene, series, environment.theme, scope), Drawing.layer(h, marks, scope, series, environment.theme.background));
    };
    return Html.component({ name, props: Schema.Struct({ data, label: Schema.String }), model: Schema.Null, message: Schema.Never, reads: { environment: { provider: ChartProvider } } }).make({
        init: () => null,
        update: ($) => $.model,
        view: (h) => h.span.attrs({ role: 'img', 'aria-label': h.props.label, class: 'part-root part-Sparkline-root' }).children(h.lazy(drawScene, h.props.data, h.reads.environment, `${h.id('scene')}-`)),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sparkline };
