import { workspaceRoot } from '@nx/devkit';
import { runProcess } from '@rasm/process/run';
import { Effect, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const NonEmptyStrings = Schema.Array(Schema.NonEmptyString);

class Inventory extends Schema.Opaque<Inventory>()(
    Schema.Struct({
        domain: Schema.NonEmptyString,
        flakeRepository: Schema.NonEmptyString,
        cloudflare: Schema.Struct({ accountId: Schema.NonEmptyString, buckets: Schema.Struct({ nixCache: Schema.NonEmptyString }) }),
        chromeWebStore: Schema.Struct({ publisherId: Schema.NonEmptyString }),
        hosts: Schema.Record(Schema.NonEmptyString, Schema.Struct({ records: Schema.Struct(Struct.Record(['A', 'AAAA'], NonEmptyStrings)), ingress: Schema.NullOr(Schema.Struct({ port: Schema.Port, alpn: Schema.NonEmptyArray(Schema.NonEmptyString) })) })),
        publicServices: Schema.Record(Schema.NonEmptyString, Schema.Struct({ target: Schema.NonEmptyString, proxied: Schema.Boolean })),
        serverTags: NonEmptyStrings,
        tailscaleServices: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyArray(Schema.NonEmptyString)),
        onePasswordVault: Schema.NonEmptyString,
        secretReferences: Schema.Struct(Struct.Record(['NIX_CACHE_R2_ACCESS_KEY', 'CLOUDFLARE_DNS_TOKEN', 'NIKS3_TOKEN', 'PREVIEW_CA'], Schema.Struct({ item: Schema.NonEmptyString }))),
        nixCacheUrl: Schema.URLFromString,
        nxCacheUrl: Schema.NonEmptyString,
        otlpUrl: Schema.NonEmptyString,
        ciRunners: Schema.Record(Schema.NonEmptyString, Schema.Struct({ runner: Schema.NonEmptyString, timeout: Schema.Int })),
        repositories: Schema.Record(Schema.NonEmptyString, Schema.Struct({ doppler: Schema.NullOr(Schema.Struct(Struct.Record(['project', 'config'], Schema.NonEmptyString))) })),
        docker: Schema.Struct({
            engines: NonEmptyStrings,
            machines: Schema.Record(Schema.NonEmptyString, Schema.Struct({ dockerHost: Schema.NullOr(Schema.NonEmptyString), ...Struct.Record(['fqdn', 'user'], Schema.NonEmptyString) })),
            preview: Schema.Struct({ address: Schema.NonEmptyString, socket: Schema.NonEmptyString, ports: Schema.Struct(Struct.Record(['web', 'websecure'], Schema.Port)) }),
        }),
    }),
) {
    static readonly read = runProcess(['nix', 'eval', '--no-update-lock-file', '--inputs-from', '.', '--json', 'platform#lib', '--apply', 'lib: lib.infrastructure // { docker = lib.infrastructure.docker // { machines = builtins.mapAttrs (_: host: { inherit (host) dockerHost fqdn user; }) lib.inventory.hosts; }; }'], {
        cwd: workspaceRoot,
    }).pipe(Effect.map(Struct.get('stdout')), Effect.flatMap(Schema.decodeEffect(Schema.fromJsonString(Inventory))));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inventory };
