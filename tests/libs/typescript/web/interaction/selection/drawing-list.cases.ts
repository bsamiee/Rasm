import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { ListSelection } from '@rasm/web-interaction/selection/list';
import { MarqueeSelection } from '@rasm/web-interaction/selection/marquee';
import { defineAppHotkeys } from '@tanstack/hotkeys';
import { Array, HashSet, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const chosen = { all: ListSelection.Event.SelectedAll(), none: ListSelection.Event.Replaced({ ids: [] }) };
const keys = defineAppHotkeys({ all: { hotkey: 'Mod+A' }, none: { hotkey: 'Escape' } });

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Selected: { event: ListSelection.Event }, Roved: { event: RovingFocus.Event } });

// --- [FIXTURES] ------------------------------------------------------------------------

const DrawingList = Html.component({ name: 'DrawingList', props: Schema.Struct({ drawings: Schema.Array(Schema.String), height: Schema.Finite, plane: Schema.optional(Schema.String) }), model: ListSelection, message: Message }).make({
    init: () => ListSelection.empty,
    subscriptions: () => [Shortcuts(keys, (id) => Message.Selected({ event: chosen[id] }))],
    update: ($, message) => {
        const rules = { ids: $.props.drawings, behavior: 'replace' } as const;
        const select = (event: typeof ListSelection.Event.Type) => $.model.transition(event, rules);
        return Message.match(message, {
            Selected: ({ event }) => select(event),
            Roved: ({ event }) => RovingFocus.Event.match(event, { Moved: (moved) => select(ListSelection.ofMove(moved, rules)), Picked: () => $.model, RequestedScroll: () => $.model, Toggled: ({ id }) => select(ListSelection.Event.Toggled({ ids: [id] })) }),
        });
    },
    view: (h, { selected }) =>
        h.div.style({ transform: h.props.plane, transformOrigin: '0 0' }).children(
            h.div
                .attr('data-testid', 'canvas')
                .style({ position: 'relative', overflow: 'auto', blockSize: `${h.props.height}px`, inlineSize: '400px', userSelect: 'none', outline: '1px solid' })
                .onMount(MarqueeSelection({ item: RovingFocus.item }).pipe(Mount.map((event) => Message.Selected({ event }))))
                .children(
                    h.div
                        .attrs({ role: 'listbox', 'aria-multiselectable': 'true', 'aria-label': 'Drawings' })
                        .style({ paddingInlineEnd: '240px' })
                        .onMount(RovingFocus({}).pipe(Mount.map((event) => Message.Roved({ event }))))
                        .children(
                            h.props.drawings.map((id) =>
                                h.div
                                    .key(id)
                                    .attrs({ role: 'option', [RovingFocus.item]: id, 'aria-selected': `${HashSet.has(selected, id)}` })
                                    .style({ blockSize: '28px', marginBlockEnd: '4px', outline: HashSet.has(selected, id) ? '2px solid' : 'none' })
                                    .on('click', (press) => Message.Selected({ event: ListSelection.ofPress(id, press, { behavior: 'replace' }) }))
                                    .children(id),
                            ),
                        ),
                    h.input.attr('aria-label', 'Note').style({ position: 'absolute', insetInlineEnd: '8px', insetBlockStart: '100px', inlineSize: '80px' }),
                    h.div.style({ position: 'absolute', left: 'var(--marquee-x)', top: 'var(--marquee-y)', inlineSize: 'var(--marquee-width, 0)', blockSize: 'var(--marquee-height, 0)', outline: '1px dashed', pointerEvents: 'none' }),
                ),
            h.output.attr('aria-label', 'Reports').children(h.props.drawings.filter((id) => HashSet.has(selected, id)).join(' ')),
        ),
});

const short = { drawings: ['Plan', 'Section', 'Elevation', 'Detail', 'Schedule'], height: 240 } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const DrawingListCases = Case.make(DrawingList, { short: { props: short }, turned: { props: { ...short, plane: 'rotate(20deg) scale(0.7)' } }, scrolling: { props: { drawings: Array.makeBy(20, (at) => `A-${at + 101}`), height: 160 } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DrawingListCases };
