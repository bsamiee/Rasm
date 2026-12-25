import { Identity } from '@rasm/web-hosting/auth/identity';
import { serveApp } from '@rasm/web-hosting/serve';
import { Layer } from 'effect';
import hosting from '#/hosting.config';
import { app } from '#/server/app';
import { Tables } from '#/server/tables';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

export default serveApp(hosting, ({ DB, BUCKET }) => Tables.database.layer(DB).pipe(Layer.merge(BUCKET), app, Identity.provide(hosting.access, { development: import.meta.env.DEV })));
