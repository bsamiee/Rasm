import theme from '@rasm/portfolio/theme.config';
import { vitestConfig } from '@rasm/testing/vitest';
import { ThemePlugin } from '@rasm/web-ui/theme.node';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.withBrowser(import.meta.dirname, { plugins: [ThemePlugin(theme)] });
