import { Rendition } from '@rasm/web-media/rendition';
import { Alt } from '@rasm/web-media/view/alt';
import { Picture } from '@rasm/web-media/view/picture';
import { Array, Effect, Match, Schema, Stream, Struct } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { MediaStatus } from '#/media/status';
import type { ImageAsset } from '#/model/asset';
import { Labels } from '#/model/labels';
import { Placement } from '#/model/placement';

// --- [MODELS] --------------------------------------------------------------------------

const Presentation = Schema.Literals(['expandable', 'expanded', 'full', 'preview', 'thumbnail']);
const presentations = {
    expandable: { decorative: false, still: false, expanded: false, expands: true },
    expanded: { decorative: false, still: false, expanded: true, expands: false },
    full: { decorative: false, still: false, expanded: false, expands: false },
    preview: { decorative: false, still: true, expanded: false, expands: false },
    thumbnail: { decorative: true, still: true, expanded: false, expands: false },
} as const satisfies Record<typeof Presentation.Type, { readonly decorative: boolean; readonly still: boolean; readonly expanded: boolean; readonly expands: boolean }>;

const MediaElementProps = Schema.Struct({
    placement: Schema.toType(Placement),
    active: Schema.Boolean,
    priority: Schema.Boolean,
    presentation: Presentation,
});

const MediaElementModel = Schema.Struct({
    attempt: Schema.Int,
    failed: Schema.Boolean,
});

const MediaElementMessage = UiSchema.TaggedEnum({
    FailedLoad: {},
    ClickedRetry: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const sources = ({ renditions }: ImageAsset) => Array.map(renditions ?? [], ({ width, mime, href }) => ({ width, mime, src: href }));

const LazyPdfSheet = Component.lazy('PdfSheet', () => import('#/media/pdf-sheet').then((module) => module.PdfSheet));

const MountVideoPlayback = Mount.make('VideoPlayback', { args: Struct.pick(MediaElementProps.fields, ['active']) }, (node: HTMLVideoElement, initialArgs, changes) =>
    changes.pipe(
        Stream.prepend([initialArgs]),
        Stream.filter(({ active }) => !active),
        Stream.runForEach(() => Effect.sync(() => node.pause())),
        Effect.as(Component.noop),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaElement = Object.assign(
    Html.component({
        name: 'MediaElement',
        props: MediaElementProps,
        model: MediaElementModel,
        message: MediaElementMessage,
    }).make({
        init: () => ({ attempt: 0, failed: false }),
        update: {
            FailedLoad: ($) => $.evolve({ failed: true }),
            ClickedRetry: ($) => $.evolve({ attempt: $.model.attempt + 1, failed: false }),
        },
        view: (h, model) => {
            const { placement, active, priority, presentation } = h.props;
            const { decorative, still, expanded, expands } = presentations[presentation];
            const label = decorative ? '' : Labels.placementAlt(placement);
            const alt = decorative ? Alt.cases.Decorative.make({}) : Alt.cases.Described.make({ text: label });
            return model.failed
                ? MediaStatus.failure(h, { asset: placement.asset, message: 'Video failed to play', onRetry: MediaElementMessage.ClickedRetry() })
                : Match.value(placement).pipe(
                      Match.discriminatorsExhaustive('kind')({
                          pdf: ({ asset, page }) =>
                              LazyPdfSheet(h, {
                                  key: `pdf-${asset.id}-${page.number}-${expanded}`,
                                  props: { asset, page, expanded },
                                  fallback: (result) => (result._tag === 'Failure' ? MediaStatus.failure(h, { asset, message: 'PDF viewer failed to load' }) : MediaStatus.loading(h)),
                              }),
                          video: ({ poster, asset: { width, height, href } }) =>
                              still && poster !== undefined
                                  ? Picture(h, {
                                        key: `poster-${poster.id}`,
                                        props: { image: poster, src: poster.href, sources: sources(poster), alt, sizes: '100vw', priority: 'deferred' },
                                    })
                                  : h.video
                                        .key(`video-${model.attempt}`)
                                        .attrs({
                                            ...(decorative ? { 'aria-hidden': 'true' } : { 'aria-label': label }),
                                            controls: still ? undefined : '',
                                            height: `${height}`,
                                            playsinline: '',
                                            poster: poster?.href,
                                            preload: active || still || priority || expands ? 'metadata' : 'none',
                                            src: href,
                                            width: `${width}`,
                                        })
                                        .on('error', MediaElementMessage.FailedLoad())
                                        .onMount(MountVideoPlayback({ active })),
                          image: (image) =>
                              Picture(h, {
                                  key: `image-${image.asset.id}`,
                                  props: {
                                      image: image.asset,
                                      src: image.asset.href,
                                      sources: expanded ? [] : sources(image.asset),
                                      alt,
                                      ...Match.value(image).pipe(
                                          Match.when({ role: 'photograph', framing: { mode: 'cover' } }, ({ framing: { x, y } }) => ({ focus: Rendition.Focus.make({ x: x / Placement.focus.maximum, y: y / Placement.focus.maximum }) })),
                                          Match.orElse(() => ({})),
                                      ),
                                      sizes: '100vw',
                                      priority: Match.value({ priority, active, eager: expanded || expands }).pipe(
                                          Match.when({ priority: true }, () => 'critical' as const),
                                          Match.when({ active: true, eager: true }, () => 'visible' as const),
                                          Match.when({ active: true }, () => 'deferred' as const),
                                          Match.orElse(() => 'hidden' as const),
                                      ),
                                  },
                              }),
                      }),
                  );
        },
    }),
    { Presentation, presentations },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaElement };
