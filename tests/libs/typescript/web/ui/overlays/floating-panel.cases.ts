import { LocaleProvider } from '@rasm/web-ui/localization';
import { FloatingPanel } from '@rasm/web-ui/overlays/floating-panel';
import { Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Moved: { x: Schema.Finite, y: Schema.Finite }, Pressed: {} });

const Board = Html.component({ name: 'Board', props: Schema.Struct({ language: Schema.optionalKey(Schema.String) }), model: Schema.Struct({ position: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }), count: Schema.Int }), message: Message }).make({
    init: () => ({ position: { x: 0, y: 0 }, count: 0 }),
    update: { Moved: ($, position) => $.evolve({ position: Struct.pick(position, ['x', 'y']) }), Pressed: ($) => $.evolve({ count: (previous) => previous + 1 }) },
    view: (h, { position, count }) => {
        const locale = new Intl.Locale(h.props.language ?? 'en');
        return LocaleProvider.region(h, {
            locale,
            view: (region, attributes) =>
                region.main
                    .attrs(attributes)
                    .children(
                        FloatingPanel(region, { title: 'Layers', trigger: region.button.children('Open layers'), placement: 'top-start', summary: 'Four layers', detachable: true, position, onMove: Message.Moved, children: () => region.button.on('click', Message.Pressed()).children(`Pressed ${count}`) }),
                        region.output.attr('aria-label', 'Count').children(`${count}`),
                    ),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FloatingPanelCases = Case.make(Board, { page: { props: {} }, persian: { props: { language: 'fa' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FloatingPanelCases };
