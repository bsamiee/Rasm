import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';

// --- [OPERATIONS] ----------------------------------------------------------------------

const joinSlots = <Msg, R>(h: Html.H<Msg>, ...slots: readonly View.Input<Msg, R>[]) => h.span.attr('part', 'slots').children(...slots);

// --- [EXPORTS] -------------------------------------------------------------------------

export { joinSlots };
