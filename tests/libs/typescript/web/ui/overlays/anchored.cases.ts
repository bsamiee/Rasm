import { Localized } from '@rasm/web-ui/localized';
import { OverlayPopover } from '@rasm/web-ui/overlays/popover';
import { OverlayPreviewCard } from '@rasm/web-ui/overlays/preview-card';
import { OverlayTooltip } from '@rasm/web-ui/overlays/tooltip';
import { Part } from '@rasm/web-ui/part';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ RequestedOpen: { open: Schema.Boolean }, PressedZoom: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Sheet = Html.component({ name: 'Sheet', props: Schema.Struct({ language: Schema.optionalKey(Schema.String), isControlled: Schema.optionalKey(Schema.Boolean) }), model: Schema.Struct({ requests: Schema.Array(Schema.Boolean), isZoomed: Schema.Boolean }), message: Message }).make({
    init: () => ({ requests: [], isZoomed: false }),
    update: { RequestedOpen: ($, { open }) => $.evolve({ requests: (previous) => [...previous, open] }), PressedZoom: ($) => $.evolve({ isZoomed: true }) },
    view: (h, { requests, isZoomed }) => {
        const { language = 'en', isControlled = false } = h.props;
        return Localized(h, {
            props: { locale: new Intl.Locale(language) },
            view: (region) =>
                h.main
                    .attrs(region)
                    .style({ padding: '6rem' })
                    .children(
                        OverlayPopover(h, { key: 'filter', title: 'Filter', trigger: h.button.children('Filter'), ...(isControlled && { open: false }), onOpen: (open) => Message.RequestedOpen({ open }), children: () => h.input.attr('aria-label', 'Name') }),
                        OverlayPopover(h, { key: 'layers', triggers: [h.button.id('walls').children('Walls'), h.button.id('doors').children('Doors')], children: ({ triggerId }) => h.p.children(`About ${triggerId}`) }),
                        OverlayPopover(h, { key: 'lock', title: 'Lock', modal: true, trigger: h.button.children('Lock'), children: () => h.input.attr('aria-label', 'Reason') }),
                        h.button.id('canvas').on('click', Message.PressedZoom()).children('Zoom'),
                        OverlayPopover(h, { key: 'level', title: 'Zoom level', anchor: 'canvas', open: isZoomed, children: () => '120 %' }),
                        h.p.children('Drawn after ', OverlayPreviewCard(h, { trigger: h.a.attr('href', '#plan').children('the first plan'), children: () => h.p.children('Plan of 1931') }), '.'),
                        OverlayTooltip(h, { key: 'bold', text: 'Bold', shortcut: 'Mod+B', trigger: Part(h.button, 'button', { shape: 'square' }).attr('aria-label', 'Bold').children('B') }),
                        Part(h.button, 'button', { shape: 'square' }).attrs({ 'aria-label': 'Undo', 'aria-keyshortcuts': 'Control+Z' }).children('↶'),
                        h.button.attrs({ 'aria-disabled': 'true', 'aria-description': 'Nothing is selected' }).children('Remove'),
                        h.button.children('Save'),
                        h.p.id('cut').style({ inlineSize: '6rem', overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }).children('Courtyard section through the north stair'),
                        h.p.id('whole').style({ inlineSize: '20rem', overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }).children('Section'),
                        h.output.attr('aria-label', 'Requests').children(requests.join(' ')),
                        OverlayTooltip(h, { delay: 60 }),
                    ),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const AnchoredCases = Case.make(Sheet, { page: { props: {} }, persian: { props: { language: 'fa' } }, controlled: { props: { isControlled: true } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AnchoredCases };
