import { CommandRegistry } from '@rasm/web-ui/commands/registry';
import { Localized } from '@rasm/web-ui/localized';
import { FloatingPanel } from '@rasm/web-ui/overlays/floating-panel';
import { Question } from '@rasm/web-ui/overlays/question';
import { Layer, Schema, Struct } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const ClearMessage = UiSchema.TaggedEnum({ Pressed: {}, Answered: { answer: Schema.String } });
const Message = UiSchema.TaggedEnum({ Moved: { x: Schema.Finite, y: Schema.Finite }, Pressed: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const ClearButton = Html.component({ name: 'ClearButton', model: Schema.String, message: ClearMessage }).make({
    init: () => 'Clear layers',
    update: { Pressed: ($) => $.run(Question.command({ title: 'Clear all layers?', answers: [{ label: 'Clear', value: ClearMessage.Answered({ answer: 'cleared' }) }] })), Answered: (_, { answer }) => answer },
    view: (h, label) => h.button.attr('aria-description', 'Asks before it clears').on('click', ClearMessage.Pressed()).children(label),
});

const Board = Html.component({ name: 'Board', props: Schema.Struct({ language: Schema.optionalKey(Schema.String) }), model: Schema.Struct({ position: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }), count: Schema.Int }), message: Message, reads: Localized.reads }).make({
    init: () => ({ position: { x: 0, y: 0 }, count: 0 }),
    update: { Moved: ($, position) => $.evolve({ position: Struct.pick(position, ['x', 'y']) }), Pressed: ($) => $.evolve({ count: (previous) => previous + 1 }) },
    view: (h, { position, count }) =>
        CommandRegistry(h, {
            view: () =>
                Localized(h, {
                    props: { locale: new Intl.Locale(h.props.language ?? 'en') },
                    view: (attributes) =>
                        h.main
                            .attrs(attributes)
                            .children(
                                FloatingPanel(h, {
                                    title: 'Layers',
                                    trigger: h.button.children('Open layers'),
                                    placement: 'top-start',
                                    summary: 'Four layers',
                                    detachable: true,
                                    position,
                                    onMove: Message.Moved,
                                    children: () => h.div.children(h.button.on('click', Message.Pressed()).children(`Pressed ${count}`), ClearButton(h, {}), CommandRegistry.offer(h, [{ id: 'press', label: 'Press', shortcut: 'Alt+K', message: Message.Pressed() }])),
                                }),
                                h.output.attr('aria-label', 'Count').children(`${count}`),
                            ),
                }),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const layer = Layer.provideMerge(Question.layer, AtomRegistry.layer);

const FloatingPanelCases = Case.make(Board, { page: { props: {}, layer }, persian: { props: { language: 'fa' }, layer } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FloatingPanelCases };
