import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { Localized } from '@rasm/web-ui/localized';
import { OverlayDialog } from '@rasm/web-ui/overlays/dialog';
import { Option, Schema } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { CompositionGrid } from '#/media/composition-grid';
import { Labels } from '#/model/labels';
import { Portfolio } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

const ContactSheetProps = Schema.Struct({ open: Schema.Boolean, popupId: Schema.String, title: Schema.String, compositions: Portfolio.Composition.pipe(Schema.toType, Schema.Array), selected: Portfolio.Composition.fields.id });
const ContactSheetMessage = UiSchema.TaggedEnum({ RequestedClose: {}, MovedSlide: { id: Schema.String } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const picked = RovingFocus.Event.isAnyOf(['Picked', 'Toggled']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const ContactSheet = Html.component({ name: 'ContactSheet', props: ContactSheetProps, model: Schema.Null, message: ContactSheetMessage, events: ContactSheetMessage, reads: Localized.reads }).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    view: (h) => {
        const { props } = h;
        const pick = (id: string) => (id === props.selected ? ContactSheetMessage.RequestedClose() : ContactSheetMessage.MovedSlide({ id }));
        return OverlayDialog(h, {
            key: 'contact-sheet-dialog',
            open: props.open,
            id: props.popupId,
            title: 'Contact sheet',
            description: props.title,
            onOpen: () => ContactSheetMessage.RequestedClose(),
            children: () =>
                h.div
                    .class('contact-sheet-list')
                    .attrs({ 'data-scroll': '', role: 'listbox', 'aria-label': `Compositions in ${props.title}` })
                    .onMount(RovingFocus({ current: props.selected, typeahead: true }).pipe(Mount.map((event) => (picked(event) ? pick(event.id) : Component.noop))))
                    .children(
                        props.compositions.map((composition, slide) => {
                            const ordinal = `Composition ${Labels.format.paddedNumber(slide + 1, props.compositions.length)}`;
                            const caption = Portfolio.Composition.caption(composition);
                            const selected = composition.id === props.selected;
                            return h.div
                                .key(composition.id)
                                .class('contact-sheet-tile')
                                .attrs({ role: 'option', 'aria-selected': `${selected}`, 'aria-label': Option.getOrElse(caption, () => ordinal), 'data-selected': selected ? '' : undefined, autofocus: selected ? '' : undefined, [RovingFocus.item]: composition.id })
                                .on('click', pick(composition.id))
                                .children(
                                    CompositionGrid(h, { active: false, composition, presentation: 'thumbnail' }),
                                    h.div
                                        .class('contact-sheet-label', 'caption')
                                        .attr('data-stack', '2xs')
                                        .children(h.span.class('eyebrow', 'meta').children(ordinal), Option.match(caption, { onNone: () => undefined, onSome: (text) => h.span(text) })),
                                );
                        }),
                    ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ContactSheet };
