import { extensionVite } from '@rasm/web-extension/vite.node';
import { uiVite } from '@rasm/web-ui/vite.node';
import { defineConfig } from 'vite';
import theme from '#/theme.config';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({ plugins: [extensionVite({ plugins: () => [uiVite(theme, { inline: { selector: ':host > [popover]', declarations: 'unregistered' } })] })] });
