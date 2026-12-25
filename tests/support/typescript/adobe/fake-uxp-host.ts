import { layer } from '@effect/platform-node/NodeServices';
import { UxpHost } from '@rasm/uxp/host';
import { Layer } from 'effect';
import { fakeHostObject } from '#/fake-host-object';

// --- [COMPOSITION] ---------------------------------------------------------------------

const fakeUxpHost = Layer.merge(Layer.succeed(UxpHost, { uxp: fakeHostObject<UxpHost['Service']['uxp']>({}) }), layer);

// --- [EXPORTS] -------------------------------------------------------------------------

export { fakeUxpHost };
