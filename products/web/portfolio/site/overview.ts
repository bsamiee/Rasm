import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { OverlayDialog } from '@rasm/web-ui/overlays/dialog';
import { Array, Option, Schema } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { CompositionGrid } from '#/media/composition-grid';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

const OverviewProps = Schema.Struct({ open: Schema.Boolean, popupId: Schema.String, title: Schema.String, compositions: Portfolio.Composition.pipe(Schema.toType, Schema.Array), selected: Schema.Int });

const OverviewMessage = UiSchema.TaggedEnum({ RequestedClose: {}, PickedComposition: { id: Schema.String } });

const OverviewEvents = UiSchema.TaggedEnum({ RequestedClose: {}, Selected: { slide: Schema.Int } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Overview = Html.component({ name: 'Overview', props: OverviewProps, model: Schema.Null, message: OverviewMessage, events: OverviewEvents, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: {
        RequestedClose: ($, event) => $.emit(event),
        PickedComposition: ($, picked) =>
            $.emit(
                ...Array.findFirstIndex($.props.compositions, ({ id }) => id === picked.id).pipe(
                    Option.map((slide) => OverviewEvents.Selected({ slide })),
                    Option.toArray,
                ),
            ),
    },
    view: (h) => {
        const { props } = h;
        return OverlayDialog(h, {
            key: 'overview-dialog',
            open: props.open,
            id: props.popupId,
            title: 'Contact sheet',
            description: props.title,
            onOpen: () => OverviewMessage.RequestedClose(),
            children: () =>
                h.div
                    .class('overview-list')
                    .attrs({ 'data-scroll': '', role: 'listbox', 'aria-label': `Compositions in ${props.title}` })
                    .onMount(RovingFocus({ current: props.compositions[props.selected]?.id, typeahead: true }).pipe(Mount.map((event) => (RovingFocus.Event.isAnyOf(['Picked', 'Toggled'])(event) ? OverviewMessage.PickedComposition({ id: event.id }) : Component.noop))))
                    .children(
                        props.compositions.map((composition, slide) => {
                            const ordinal = `Composition ${Labels.format.paddedNumber(slide + 1, props.compositions.length)}`;
                            const caption = Portfolio.Composition.caption(composition);
                            const selected = slide === props.selected;
                            return h.div
                                .key(composition.id)
                                .class('overview-tile')
                                .attrs({ role: 'option', 'aria-selected': `${selected}`, 'aria-label': Option.getOrElse(caption, () => ordinal), 'data-selected': selected ? '' : undefined, autofocus: selected ? '' : undefined, [RovingFocus.item]: composition.id })
                                .on('click', OverviewMessage.PickedComposition({ id: composition.id }))
                                .children(
                                    CompositionGrid(h, { active: false, composition, presentation: 'thumbnail' }),
                                    h.div
                                        .class('overview-label', 'caption')
                                        .attr('data-stack', '2xs')
                                        .children(h.span.class('eyebrow', 'meta').children(ordinal), Option.match(caption, { onNone: () => undefined, onSome: (text) => h.span(text) })),
                                );
                        }),
                    ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overview };
