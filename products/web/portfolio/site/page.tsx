import { RegistryProvider } from '@effect/atom-react';
import { Page } from '@rasm/web-hosting/rendering/page';
import { Bootstrap } from '#/model/api';
import { Site } from '#/site/site.tsx';
import { bootstrap } from '#/site/state';

// --- [COMPOSITION] ---------------------------------------------------------------------

const sitePage = new Page({
    name: 'portfolio',
    schema: Bootstrap,
    render: (value) => (
        <RegistryProvider initialValues={[[bootstrap, value]]}>
            <Site />
        </RegistryProvider>
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { sitePage };
