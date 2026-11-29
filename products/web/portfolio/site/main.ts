import { hydrate } from '@rasm/web-hosting/hydrate';
import { Effect } from 'effect';
import '#/site/theme.css';
import { sitePage } from '#/site/page.tsx';

// --- [COMPOSITION] ---------------------------------------------------------------------

Effect.runSync(sitePage.pipe(hydrate));
