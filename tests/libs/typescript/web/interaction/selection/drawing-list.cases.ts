import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { ListSelection } from '@rasm/web-interaction/selection/list';
import { MarqueeSelection } from '@rasm/web-interaction/selection/marquee';
import { defineAppHotkeys } from '@tanstack/hotkeys';
import { Array, HashSet, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Selected: { action: ListSelection.Action }, Roved: { event: RovingFocus.Event } });

// --- [FIXTURES] ------------------------------------------------------------------------

const keys = defineAppHotkeys({ all: { hotkey: 'Mod+A' }, none: { hotkey: 'Escape' } });

const chosen = { all: ListSelection.Action.All(), none: ListSelection.Action.Replaced({ ids: [] }) };

const drawn = MarqueeSelection.Event.match({ Covered: ListSelection.Action.Covered, Settled: () => ListSelection.Action.Settled(), Restored: () => ListSelection.Action.Restored() });

const DrawingList = Html.component({ name: 'DrawingList', props: Schema.Struct({ drawings: Schema.Array(Schema.String), height: Schema.Finite }), model: ListSelection.State, message: Message }).make({
    init: () => ListSelection.empty,
    subscriptions: () => [Shortcuts(keys, (id) => Message.Selected({ action: chosen[id] }))],
    update: ($, message) => {
        const rules = { ids: $.props.drawings, mode: 'multiple', behavior: 'replace' } as const;
        const select = (action: typeof ListSelection.Action.Type) => ListSelection.apply($.model, action, rules);
        return Message.match(message, {
            Selected: ({ action }) => select(action),
            Roved: ({ event }) => RovingFocus.Event.match(event, { Moved: (moved) => select(ListSelection.ofMove(moved, rules)), Activated: () => $.model, Sought: () => $.model, Toggled: ({ id }) => select(ListSelection.Action.Toggled({ ids: [id] })) }),
        });
    },
    view: (h, { selected }) =>
        h.div.children(
            h.div
                .attr('data-testid', 'canvas')
                .style({ position: 'relative', overflow: 'auto', blockSize: `${h.props.height}px`, inlineSize: '400px', userSelect: 'none', outline: '1px solid' })
                .onMount(MarqueeSelection({ item: RovingFocus.item }).pipe(Mount.map((event) => Message.Selected({ action: drawn(event) }))))
                .children(
                    h.div
                        .attrs({ role: 'listbox', 'aria-multiselectable': 'true', 'aria-label': 'Drawings' })
                        .style({ paddingInlineEnd: '200px' })
                        .onMount(RovingFocus({}).pipe(Mount.map((event) => Message.Roved({ event }))))
                        .children(
                            h.props.drawings.map((id) =>
                                h.div
                                    .key(id)
                                    .attrs({ role: 'option', [RovingFocus.item]: id, 'aria-selected': `${HashSet.has(selected, id)}` })
                                    .style({ blockSize: '28px', marginBlockEnd: '4px', outline: HashSet.has(selected, id) ? '2px solid' : 'none' })
                                    .on('click', (press) => Message.Selected({ action: ListSelection.ofPress(id, press, { behavior: 'replace' }) }))
                                    .children(id),
                            ),
                        ),
                    h.div.style({ position: 'absolute', left: 'var(--marquee-x)', top: 'var(--marquee-y)', inlineSize: 'var(--marquee-width, 0)', blockSize: 'var(--marquee-height, 0)', outline: '1px dashed', pointerEvents: 'none' }),
                ),
            h.output.attr('aria-label', 'Reports').children(h.props.drawings.filter((id) => HashSet.has(selected, id)).join(' ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DrawingListCases = Case.make(DrawingList, { short: { props: { drawings: ['Plan', 'Section', 'Elevation', 'Detail', 'Schedule'], height: 240 } }, scrolling: { props: { drawings: Array.makeBy(20, (at) => `A-${at + 101}`), height: 160 } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DrawingListCases };
