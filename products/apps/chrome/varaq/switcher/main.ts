import { Switcher } from '#/switcher/view';

// --- [COMPOSITION] ---------------------------------------------------------------------

Switcher.run({ mode: 'overlay', key: location.hash.slice(1) });
