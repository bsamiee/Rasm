import { CacheControl } from '@rasm/http/message/cache-control';
import { WebApp } from '@rasm/web-hosting/app';
import { Duration } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosting = WebApp.make({
    name: 'portfolio',
    env: {
        DB: WebApp.Binding.Sqlite(),
        BUCKET: WebApp.Binding.Bucket({
            abortMultipartUpload: Duration.weeks(1),
            expire: { production: {}, preview: { '': Duration.weeks(1) } },
            infrequentAccess: {},
            cors: [{ origins: ['*'], methods: ['PUT', 'POST', 'GET', 'DELETE'], headers: ['Content-Type', 'If-None-Match'], exposeHeaders: ['ETag'], maxAge: Duration.days(1) }],
        }),
    },
    access: { allowedEmails: ['b.samiee93@gmail.com'] },
    cache: { document: CacheControl.noStore },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default hosting;
