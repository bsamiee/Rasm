import { ExtensionPage } from '@rasm/web-extension/page';
import { switcherPanel } from '#/switcher/panel';
import 'virtual:@rasm/web-ui/theme.css';
import '#/switcher/page.css';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

ExtensionPage.run(switcherPanel);
