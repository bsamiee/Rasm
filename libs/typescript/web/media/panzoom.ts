import PanzoomLibrary from '@panzoom/panzoom';
import { Lucide } from '@rasm/web-ui/icons/lucide';
import { Effect, Schema, Stream } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Toolbar } from 'effect/ui/kit';
import { ArrowUpRight, Minus, Plus } from 'lucide';

// --- [MODELS] --------------------------------------------------------------------------

const PanzoomAction = Schema.TaggedUnion({
    ZoomIn: {},
    ZoomOut: {},
    Reset: {},
});

const PanzoomMountArgs = Schema.Struct({
    minScale: Schema.optional(Schema.Finite),
    maxScale: Schema.optional(Schema.Finite),
    step: Schema.optional(Schema.Finite),
    animate: Schema.Boolean,
    contain: Schema.optional(Schema.Literals(['inside', 'outside'])),
    actionSeq: Schema.Int,
    action: Schema.NullOr(PanzoomAction),
});

const PanzoomProps = Schema.Struct({
    href: Schema.String,
    reducedMotion: Schema.optional(Schema.Boolean),
    minScale: Schema.optional(Schema.Finite),
    maxScale: Schema.optional(Schema.Finite),
    step: Schema.optional(Schema.Finite),
    contain: Schema.optional(Schema.Literals(['inside', 'outside'])),
    className: Schema.optional(Schema.String),
    controlsClass: Schema.optional(Schema.String),
    stageClass: Schema.optional(Schema.String),
});

const PanzoomModel = Schema.Struct({
    actionSeq: Schema.Int,
    action: Schema.NullOr(PanzoomAction),
});

const PanzoomMessage = UiSchema.TaggedEnum({
    IssuedAction: { action: PanzoomAction },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const toLibraryOptions = (args: typeof PanzoomMountArgs.Type) => ({
    animate: args.animate,
    ...(args.minScale === undefined ? {} : { minScale: args.minScale }),
    ...(args.maxScale === undefined ? {} : { maxScale: args.maxScale }),
    ...(args.step === undefined ? {} : { step: args.step }),
    ...(args.contain === undefined ? {} : { contain: args.contain }),
});

const applyPanzoomUpdate = (instance: ReturnType<typeof PanzoomLibrary>, lastActionSeq: number, next: typeof PanzoomMountArgs.Type): number => {
    instance.setOptions(toLibraryOptions(next));
    if (next.actionSeq > lastActionSeq && next.action !== null) {
        PanzoomAction.match(next.action, {
            ZoomIn: () => {
                instance.zoomIn({ animate: next.animate });
            },
            ZoomOut: () => {
                instance.zoomOut({ animate: next.animate });
            },
            Reset: () => {
                instance.reset({ animate: next.animate });
            },
        });
        return next.actionSeq;
    }
    return lastActionSeq;
};

const destroyPanzoom = (mounted: ReturnType<typeof PanzoomLibrary>) =>
    Effect.sync(() => {
        mounted.destroy();
    });

const attachPanzoom = Effect.fnUntraced(function* (node: HTMLElement, initialArgs: typeof PanzoomMountArgs.Type, changes: Stream.Stream<typeof PanzoomMountArgs.Type>) {
    const instance = yield* Effect.acquireRelease(
        Effect.sync(() => PanzoomLibrary(node, toLibraryOptions(initialArgs))),
        destroyPanzoom,
    );
    const wheelTarget = node.parentElement ?? node;
    const onWheel = (event: WheelEvent) => {
        instance.zoomWithWheel(event);
    };
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            wheelTarget.addEventListener('wheel', onWheel, { passive: false });
        }),
        () =>
            Effect.sync(() => {
                wheelTarget.removeEventListener('wheel', onWheel);
            }),
    );
    yield* changes.pipe(
        Stream.runFold(
            () => initialArgs.actionSeq,
            (lastActionSeq, next) => applyPanzoomUpdate(instance, lastActionSeq, next),
        ),
    );
    return Component.noop;
}, Effect.scoped);

const AttachPanzoom = Mount.make('AttachPanzoom', { args: PanzoomMountArgs }, attachPanzoom);

// --- [COMPOSITION] ---------------------------------------------------------------------

const PanzoomComponent = Html.component({
    name: 'Panzoom',
    props: PanzoomProps,
    model: PanzoomModel,
    message: PanzoomMessage,
    slots: ['content'] as const,
}).make({
    init: () => ({ actionSeq: 0, action: null }),
    update: {
        IssuedAction: ($, { action }) => $.evolve({ actionSeq: $.model.actionSeq + 1, action }),
    },
    view: (h, model) => {
        const { props } = h;
        const animate = props.reducedMotion !== true;
        const toolbarItems = [{ value: 'zoom-out' }, { value: 'fit' }, { value: 'zoom-in' }];
        return h.div.class(props.className).children(
            h.div.class(props.controlsClass).children(
                Toolbar(h, {
                    key: 'panzoom-toolbar',
                    props: { items: toolbarItems },
                    view: (toolbar) =>
                        toolbar
                            .root(h.div)
                            .attr('aria-label', 'Zoom')
                            .children(
                                Button(h, {
                                    element: toolbar.button({ element: h.button.key('zoom-out'), value: 'zoom-out' }),
                                    onPress: PanzoomMessage.IssuedAction({ action: { _tag: 'ZoomOut' } }),
                                })
                                    .attr('aria-label', 'Zoom out')
                                    .children(Lucide(h, Minus, { size: 16 })),
                                Button(h, {
                                    element: toolbar.button({ element: h.button.key('fit'), value: 'fit' }),
                                    onPress: PanzoomMessage.IssuedAction({ action: { _tag: 'Reset' } }),
                                }).children('Fit'),
                                Button(h, {
                                    element: toolbar.button({ element: h.button.key('zoom-in'), value: 'zoom-in' }),
                                    onPress: PanzoomMessage.IssuedAction({ action: { _tag: 'ZoomIn' } }),
                                })
                                    .attr('aria-label', 'Zoom in')
                                    .children(Lucide(h, Plus, { size: 16 })),
                            ),
                }),
                h.a.attrs({ href: props.href, rel: 'noreferrer', target: '_blank' }).children('Original', Lucide(h, ArrowUpRight, { size: 16 })),
            ),
            h.div.class(props.stageClass).children(
                h.div
                    .onMount(
                        AttachPanzoom({
                            minScale: props.minScale,
                            maxScale: props.maxScale,
                            step: props.step,
                            animate,
                            contain: props.contain,
                            actionSeq: model.actionSeq,
                            action: model.action,
                        }),
                    )
                    .children(h.slots.content),
            ),
        );
    },
});

const Panzoom = Object.assign(PanzoomComponent, {
    Attach: AttachPanzoom,
    Action: PanzoomAction,
    Props: PanzoomProps,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Panzoom };
