import { Icon } from '@rasm/web-ui/display/icon';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Button, Toolbar } from 'effect/ui/kit';
import { ArrowUpRight, Minus, Plus } from 'lucide';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Panzoom = Html.component({
    name: 'Panzoom',
    props: Schema.Struct({ href: Schema.String }),
    model: Schema.Null,
    message: Schema.Never,
    slots: ['content'] as const,
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        Viewport(h, {
            key: 'viewport',
            props: { step: Math.exp(0.3), wheel: 0.01, bounds: { minimum: 1, maximum: 4 }, keys: true },
            view: (viewport) =>
                h.div.class('viewer-panzoom').children(
                    h.div.class('viewer-controls').children(
                        Toolbar(h, {
                            key: 'panzoom-toolbar',
                            props: { items: [{ value: 'zoom-out' }, { value: 'fit' }, { value: 'zoom-in' }] },
                            view: (tb) =>
                                tb
                                    .root(h.div)
                                    .attr('aria-label', viewport.labels.zoom)
                                    .children(
                                        Button(h, { element: viewport.zoomOut(tb.button({ element: h.button.key('zoom-out'), value: 'zoom-out' })) })
                                            .attr('aria-label', viewport.labels.zoomOut)
                                            .children(Icon(h, { key: 'zoom-out', props: { icon: Minus } })),
                                        Button(h, { element: viewport.reset(tb.button({ element: h.button.key('fit'), value: 'fit' })) }).children('Fit'),
                                        Button(h, { element: viewport.zoomIn(tb.button({ element: h.button.key('zoom-in'), value: 'zoom-in' })) })
                                            .attr('aria-label', viewport.labels.zoomIn)
                                            .children(Icon(h, { key: 'zoom-in', props: { icon: Plus } })),
                                    ),
                        }),
                        h.a.attrs({ href: h.props.href, rel: 'noreferrer', target: '_blank' }).children('Original', Icon(h, { key: 'original', props: { icon: ArrowUpRight } })),
                    ),
                    viewport.frame(h.div.class('viewer-stage')).children(viewport.surface(h.div.class('viewer-surface')).children(h.slots.content)),
                ),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Panzoom };
