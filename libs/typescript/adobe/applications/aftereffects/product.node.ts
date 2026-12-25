import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { Declaration } from '@rasm/object-model/declaration';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Effect, Schema } from 'effect';
import { Host } from 'effect/net';
import { reference } from '#/dist/reference';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeClasses = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(Declaration.cases.Class)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const AfterEffectsProduct = { code: UxpManifest.hosts.aftereffects.product, declarations: () => Effect.map(decodeClasses(reference), DeclarationCatalog.of), server: { hosts: Array.map(['127.0.0.1:3100', '127.0.0.1:3000'], Host.hostPortFromStringUnsafe), path: 'aftereffects/mcp' } } as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffectsProduct };
