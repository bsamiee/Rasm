import { Catalog } from '@rasm/database/catalog';
import { serve } from '@rasm/web-hosting/server';
import { Layer } from 'effect';
import hosting from '#/hosting.config';
import { app } from '#/server/app';
import { catalog } from '#/server/catalog';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default serve.html(hosting, ({ DB, BUCKET }) => Catalog.layer(catalog, DB).pipe(Layer.merge(BUCKET), app), { development: import.meta.env.DEV });
