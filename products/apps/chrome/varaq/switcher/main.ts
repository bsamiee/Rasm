import { localize } from '@rasm/web-extension/localize';
import { Effect } from 'effect';
import { openSwitcher } from '#/switcher/view';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

localize(document.documentElement);
openSwitcher.pipe(Effect.ignoreCause({ log: 'Warn' }), Effect.runFork);
