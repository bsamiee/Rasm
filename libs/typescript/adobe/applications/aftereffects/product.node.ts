import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { Declaration } from '@rasm/object-model/declaration';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Effect, Schema } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { classes } from '#/dist/classes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeClasses = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(Declaration.cases.Class)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const AfterEffectsProduct = { code: UxpManifest.hosts.aftereffects.product, declarations: Effect.map(decodeClasses(classes), DeclarationCatalog.of), server: { hosts: [3100, 3000].map((port) => Host.hostPortUnsafe(NetAddress.ipv4Loopback, port)), path: 'aftereffects/mcp' } } as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffectsProduct };
