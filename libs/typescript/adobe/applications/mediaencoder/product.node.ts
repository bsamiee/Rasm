import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Cause, Effect, FileSystem, Path } from 'effect';
import { Host, NetAddress } from 'effect/net';
import { readMediaEncoderDeclarations } from '#/declarations.node';

// --- [COMPOSITION] ---------------------------------------------------------------------

const MediaEncoderProduct = {
    code: UxpManifest.hosts.ame.product,
    declarations: Effect.fnUntraced(function* (application?: { readonly url: URL }) {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const { url } = yield* Effect.mapError(Effect.fromNullishOr(application), () => new Cause.NoSuchElementError('An installed Media Encoder states its classes in its own bundle, and no application was given'));
        return yield* Effect.flatMap(files.readFileString(yield* path.fromFileUrl(new URL('Contents/Resources/json/ScriptingAPIManifest.json', url))), readMediaEncoderDeclarations);
    }),
    server: { hosts: [Host.hostPortUnsafe(NetAddress.ipv6Loopback, 3001)], path: 'ame/mcp' },
} as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaEncoderProduct };
