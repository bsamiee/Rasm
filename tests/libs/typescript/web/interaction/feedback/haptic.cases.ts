import { Haptic } from '@rasm/web-interaction/feedback/haptic';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Stepped: {}, Muted: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const StepButton = Html.component({ name: 'StepButton', model: Schema.Struct({ silent: Schema.Boolean }), message: Message }).make({
    init: () => ({ silent: false }),
    update: { Stepped: ($) => $.run(Haptic.make({ pattern: 'level-change', silent: $.model.silent })), Muted: ($) => $.evolve({ silent: true }) },
    view: (h) => h.div.children(h.button.on('click', Message.Stepped()).children('Step'), h.button.on('click', Message.Muted()).children('Mute')),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const HapticCases = Case.make(StepButton, { every: { layer: Haptic.layer({ interval: 0, patterns: { 'level-change': [30, 10] } }) }, rare: { layer: Haptic.layer({ interval: '1 hour' }) } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HapticCases };
