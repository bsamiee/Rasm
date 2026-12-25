import { serveApp } from '@rasm/web-hosting/serve';
import { Layer } from 'effect';
import { HttpRouter } from 'effect/http';
import { HttpApiBuilder } from 'effect/http-api';
import hosting from '#/hosting.config';
import { Api } from '#/model/api';
import { Assets } from '#/server/assets';
import { Documents } from '#/server/documents';
import { Tables } from '#/server/tables';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

export default serveApp(hosting, ({ DB, BUCKET }) => {
    const services = Layer.merge(Tables.database.layer(DB), BUCKET);
    return HttpApiBuilder.layer(Api).pipe(Layer.provide([Documents, Assets]), HttpRouter.provideRequest(services), Layer.provide(services));
});
