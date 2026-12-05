import { hydrate } from '@rasm/web-hosting/react/hydrate';
import { Effect } from 'effect';
import '#/site/theme.css';
import { sitePage } from '#/site/page.tsx';

// --- [COMPOSITION] ---------------------------------------------------------------------

hydrate(sitePage).pipe(Effect.runSync);
