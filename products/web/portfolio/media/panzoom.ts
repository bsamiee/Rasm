import { Icon } from '@rasm/web-ui/display/icon';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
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
                h.div
                    .class('viewer')
                    .attr('data-stack', '2xs')
                    .children(
                        h.div
                            .class('viewer-controls')
                            .attrs({ 'data-row': '', 'data-scroll': '' })
                            .children(
                                viewport
                                    .toolbar(h.div)
                                    .attr('data-row', '')
                                    .children(
                                        Button(h, { element: viewport.zoomOut(h.button.key('zoom-out').class('button', 'button-ghost')) })
                                            .attr('aria-label', viewport.labels.zoomOut)
                                            .children(Icon(h, { key: 'zoom-out', props: { icon: Minus } })),
                                        Button(h, { element: viewport.reset(h.button.key('fit').class('button', 'button-ghost')) }).children('Fit'),
                                        Button(h, { element: viewport.zoomIn(h.button.key('zoom-in').class('button', 'button-ghost')) })
                                            .attr('aria-label', viewport.labels.zoomIn)
                                            .children(Icon(h, { key: 'zoom-in', props: { icon: Plus } })),
                                    ),
                                h.a
                                    .class('quiet-link')
                                    .attrs({ href: h.props.href, rel: 'noreferrer', target: '_blank' })
                                    .children('Original', Icon(h, { key: 'original', props: { icon: ArrowUpRight } })),
                            ),
                        viewport.frame(h.div.class('viewer-stage').attr('data-center', '')).children(viewport.surface(h.div.class('viewer-surface')).children(h.slots.content)),
                    ),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Panzoom };
