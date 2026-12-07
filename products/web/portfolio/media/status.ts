import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { assetUrl } from '#/model/api';
import { Asset } from '#/model/asset';
import type { Composition } from '#/model/placement';

// --- [OPERATIONS] ----------------------------------------------------------------------

const loading = <Msg>(h: Html.H<Msg>) => h.output.class('media-loading').children('Loading…');

const failure = <Msg>(
    h: Html.H<Msg>,
    options: {
        readonly asset: Composition['items'][number]['asset'];
        readonly message: string;
        readonly onRetry?: Msg | undefined;
    },
) =>
    h.output.class('media-failure').children(
        h.span(options.message),
        options.onRetry === undefined ? undefined : Button(h, { onPress: options.onRetry }).class('button', 'button-outline').children('Try again'),
        h.a
            .class('text-link')
            .attrs({ href: assetUrl(options.asset.id), rel: 'noreferrer', target: '_blank' })
            .children(
                Asset.match(options.asset, {
                    image: () => 'Open original image',
                    video: () => 'Open original video',
                    pdf: () => 'Open original PDF',
                }),
            ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaStatus = { loading, failure } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaStatus };
