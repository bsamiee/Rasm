import { Icon } from '@rasm/web-ui/display/icon';
import type { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { ArrowUpRight } from 'lucide';
import { Asset } from '#/model/asset';

// --- [OPERATIONS] ----------------------------------------------------------------------

const original = <Msg>(h: Html.H<Msg>, asset: typeof Asset.Type, page?: number) => h.a.class('quiet-link').attrs({ href: Asset.href(asset) + (page === undefined ? '' : `#page=${page}`), rel: 'noreferrer', target: '_blank' });

const MediaStatus = {
    original: <Msg>(h: Html.H<Msg>, asset: typeof Asset.Type, page?: number) => original(h, asset, page).children('Original', Icon(h, ArrowUpRight)),
    loading: <Msg>(h: Html.H<Msg>) => h.output.class('media-loading', 'meta').attr('data-center', '').children('Loading…'),
    retry: <Msg>(h: Html.H<Msg>, { attempt, onRetry }: { readonly attempt: number; readonly onRetry: Msg }) => (attempt === 0 ? Button(h, { onPress: onRetry }).class('button').children('Retry') : h.a.class('button').attrs({ href: '', rel: 'external' }).children('Load page again')),
    failure: <Msg>(h: Html.H<Msg>, { asset, message, attempt = 0, onRetry }: { readonly asset: typeof Asset.Type; readonly message: string; readonly attempt?: number; readonly onRetry?: Msg | undefined }) =>
        h.output
            .class('media-failure', 'caption')
            .attr('data-stack', 'xs')
            .children(h.span(message), onRetry === undefined ? undefined : MediaStatus.retry(h, { attempt, onRetry }).class('button-outline'), original(h, asset).children(Asset.match(asset, { image: () => 'Open original image', video: () => 'Open original video', pdf: () => 'Open original PDF' }))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaStatus };
