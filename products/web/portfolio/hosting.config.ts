import { CacheControl } from '@rasm/http/message/cache-control';
import { App } from '@rasm/web-hosting/app';
import { ByteSize, Duration } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosting = App.make({
    name: 'portfolio',
    env: {
        DB: App.Binding.Sqlite(),
        BUCKET: App.Binding.Bucket({
            abortMultipartUpload: Duration.weeks(1),
            expire: { production: {}, preview: { '': Duration.weeks(1) } },
            infrequentAccess: {},
            cors: [{ origins: ['*'], methods: ['PUT', 'POST', 'GET', 'DELETE'], headers: ['Content-Type', 'If-None-Match'], exposeHeaders: ['ETag'], maxAge: Duration.days(1) }],
        }),
    },
    access: { allowedEmails: ['b.samiee93@gmail.com'] },
    cache: { document: CacheControl.noStore },
    limits: { cpus: 1, memory: ByteSize.gibibytes(1) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default hosting;
