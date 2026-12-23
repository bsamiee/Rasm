import { Switcher } from '#/switcher/view';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Switcher.run({ mode: 'overlay', key: location.hash.slice(1) });
