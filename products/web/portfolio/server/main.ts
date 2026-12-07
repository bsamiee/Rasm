import { Catalog } from '@rasm/database/catalog';
import { serve } from '@rasm/web-hosting/server';
import { Layer } from 'effect';
import hosting from '#/hosting.config';
import { app } from '#/server/app';
import { PortfolioCatalog } from '#/server/catalog';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default serve.html(hosting, ({ DB, BUCKET }) => Catalog.layer(PortfolioCatalog.catalog, DB).pipe(Layer.merge(BUCKET), app), { development: import.meta.env.DEV });
