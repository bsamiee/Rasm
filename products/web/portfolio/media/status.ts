import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { Asset } from '#/model/asset';

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaStatus = {
    loading: <Msg>(h: Html.H<Msg>) => h.output.class('media-loading', 'meta').attr('data-center', '').children('Loading…'),
    failure: <Msg>(h: Html.H<Msg>, { asset, message, onRetry }: { readonly asset: typeof Asset.Type; readonly message: string; readonly onRetry?: Msg | undefined }) =>
        h.output
            .class('media-failure', 'caption')
            .attr('data-stack', 'xs')
            .children(
                h.span(message),
                onRetry === undefined ? undefined : Button(h, { onPress: onRetry }).class('button', 'button-outline').children('Retry'),
                h.a
                    .class('quiet-link')
                    .attrs({ href: asset.href, rel: 'noreferrer', target: '_blank' })
                    .children(
                        Asset.match(asset, {
                            image: () => 'Open original image',
                            video: () => 'Open original video',
                            pdf: () => 'Open original PDF',
                        }),
                    ),
            ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaStatus };
