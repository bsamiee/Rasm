import { localize } from '@rasm/web-extension/localize';
import { Effect } from 'effect';
import { switcherView } from '#/switcher/view';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

localize(document.documentElement);
switcherView.pipe(Effect.ignoreCause({ log: 'Warn' }), Effect.runFork);
