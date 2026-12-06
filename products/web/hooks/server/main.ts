import { PgClient } from '@effect/sql-pg';
import { serve } from '@rasm/web-hosting/server';
import { Layer } from 'effect';
import { PersistedQueue } from 'effect/persistence';
import hosting from '#/hosting.config';
import { routes } from '#/server/senders';

// --- [COMPOSITION] ---------------------------------------------------------------------

export default serve(hosting, ({ POSTGRES_URL }) => routes.pipe(Layer.provide(PersistedQueue.layer.pipe(Layer.merge(PersistedQueue.layerCleanup()), Layer.provide(PersistedQueue.layerStoreSql()))), Layer.provide(PgClient.layer({ url: POSTGRES_URL }))));
