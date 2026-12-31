import { runPage } from '@rasm/web-extension/run-page';
import { switcherPanel } from '#/switcher/panel';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

switcherPanel.pipe(runPage);
