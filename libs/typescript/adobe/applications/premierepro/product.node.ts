import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { uxpDeclarations } from '@rasm/uxp/declarations.node';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Host } from 'effect/net';

// --- [COMPOSITION] ---------------------------------------------------------------------

const PremiereProProduct = {
    code: UxpManifest.hosts.premierepro.product,
    declarations: () => uxpDeclarations({ module: 'premierepro', root: '@adobe/premierepro', type: "import('@adobe/premierepro').premierepro" }),
    server: { hosts: [Host.hostPortFromStringUnsafe('127.0.0.1:3000')], path: 'premiere/mcp' },
} as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { PremiereProProduct };
