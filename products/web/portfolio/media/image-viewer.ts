import { Box } from '@rasm/vector/primitives/box';
import { Icon } from '@rasm/web-ui/display/icon';
import { PanZoomArea } from '@rasm/web-ui/pan-zoom/area';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { ArrowUpRight, Minus, Plus } from 'lucide';
import { Asset } from '#/model/asset';

// --- [COMPOSITION] ---------------------------------------------------------------------

const ImageViewer = Html.component({ name: 'ImageViewer', props: Schema.Struct({ asset: Asset.cases.image }), model: Schema.Null, message: Schema.Never, slots: ['content'] as const }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        PanZoomArea(h, {
            key: 'area',
            props: PanZoomArea.Options.make({ label: h.props.asset.name, bounds: Box.make({ x: 0, y: 0, width: h.props.asset.width, height: h.props.asset.height }), natural: { width: h.props.asset.width, height: h.props.asset.height } }),
            view: ({ actions, frame, plane, content }) =>
                h.div
                    .class('viewer')
                    .attr('data-stack', '2xs')
                    .children(
                        h.div
                            .class('viewer-controls')
                            .attrs({ 'data-row': '', 'data-scroll': '' })
                            .children(
                                h.div
                                    .attrs({ role: 'group', 'aria-label': 'Zoom', 'data-row': '' })
                                    .children(
                                        Button(h, { element: actions.out.part(h.button.key('zoom-out').class('button', 'button-ghost')) }).children(Icon(h, Minus)),
                                        Button(h, { element: actions.fit.part(h.button.key('fit').class('button', 'button-ghost')).attr('aria-label', undefined) }).children('Fit'),
                                        Button(h, { element: actions.in.part(h.button.key('zoom-in').class('button', 'button-ghost')) }).children(Icon(h, Plus)),
                                    ),
                                h.a
                                    .class('quiet-link')
                                    .attrs({ href: Asset.href(h.props.asset), rel: 'noreferrer', target: '_blank' })
                                    .children('Original', Icon(h, ArrowUpRight)),
                            ),
                        frame(h.div.class('viewer-stage')).children(plane(h.div).children(content(h.div).children(h.slots.content))),
                    ),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ImageViewer };
