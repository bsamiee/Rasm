import { vitestConfig } from '@rasm/testing/vitest';
import { Theme } from '@rasm/web-ui/theme';
import { ThemePlugin } from '@rasm/web-ui/theme.node';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig.withBrowser(import.meta.dirname, {
    plugins: [ThemePlugin(Theme.default)],
    optimizeDeps: { include: ['effect/ui/html/testing', 'effect/ui/testing'] },
});
