import { vitestConfig } from '@rasm/testing/vitest/config';
import { Theme } from '@rasm/web-ui/theme';
import { uiVite } from '@rasm/web-ui/vite.node';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { projects: { browser: { plugins: [uiVite(Theme.of({}))] } } });
