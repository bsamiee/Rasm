import { Switcher } from '#/switcher/view';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Switcher.run({ mode: globalThis.top === globalThis.window ? 'popup' : 'overlay', key: location.hash.slice(1) });
