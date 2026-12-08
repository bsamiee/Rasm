import { Catalog } from '@rasm/database/catalog';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { serve } from '@rasm/web-hosting/server';
import { Layer } from 'effect';
import hosting from '#/hosting.config';
import { app } from '#/server/app';
import { PortfolioCatalog } from '#/server/catalog';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default serve(hosting, ({ DB, BUCKET }) => Catalog.layer(PortfolioCatalog.catalog, DB).pipe(Layer.merge(BUCKET), app, Identity.provide(hosting.access, { development: import.meta.env.DEV })));
