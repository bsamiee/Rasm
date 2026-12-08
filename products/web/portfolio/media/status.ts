import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { assetUrl } from '#/model/api';
import { Asset } from '#/model/asset';

// --- [OPERATIONS] ----------------------------------------------------------------------

const loading = <Msg>(h: Html.H<Msg>) => h.output.class('media-loading').children('Loading…');

const failure = <Msg>(h: Html.H<Msg>, { asset, message, onRetry }: { readonly asset: typeof Asset.Type; readonly message: string; readonly onRetry?: Msg | undefined }) =>
    h.output.class('media-failure').children(
        h.span(message),
        onRetry === undefined ? undefined : Button(h, { onPress: onRetry }).class('button', 'button-outline').children('Try again'),
        h.a
            .class('text-link')
            .attrs({ href: assetUrl(asset.id), rel: 'noreferrer', target: '_blank' })
            .children(
                Asset.match(asset, {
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
