import { workspaceRoot } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Effect, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const read = <A, E>(schema: Schema.Codec<A, E>, field = '') =>
    run(['nix', 'eval', '--no-update-lock-file', '--inputs-from', '.', '--json', `platform#lib.infrastructure${field}`], { cwd: workspaceRoot }).pipe(Effect.map(Struct.get('stdout')), Effect.flatMap(Schema.decodeEffect(Schema.fromJsonString(schema))), Effect.cached, Effect.runSync);
const tags = Schema.Array(Schema.NonEmptyString);
const docker = Schema.Struct({ engine: Schema.NullOr(Schema.NonEmptyString), preview: Schema.Struct({ address: Schema.NonEmptyString, socket: Schema.NonEmptyString, ports: Schema.Struct(Struct.Record(['web', 'websecure'], Schema.Port)) }) });

class Inventory extends Schema.Opaque<Inventory>()(
    Schema.Struct({
        domain: Schema.NonEmptyString,
        flakeRepository: Schema.NonEmptyString,
        cloudflare: Schema.Struct({ accountId: Schema.NonEmptyString, buckets: Schema.Struct(Struct.Record(['nixCache', 'nxCache'], Schema.NonEmptyString)) }),
        chromeWebStore: Schema.Struct({ publisherId: Schema.NonEmptyString }),
        hosts: Schema.Record(Schema.NonEmptyString, Schema.Struct({ records: Schema.Struct(Struct.Record(['A', 'AAAA'], Schema.Array(Schema.NonEmptyString))), ingress: Schema.NullOr(Schema.Struct({ port: Schema.Port, alpn: Schema.NonEmptyArray(Schema.NonEmptyString) })) })),
        publicServices: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString),
        selfHostedRunners: Schema.Record(Schema.NonEmptyString, Schema.Struct({ repository: Schema.NullOr(Schema.NonEmptyString), root: Schema.NonEmptyString, workDir: Schema.NonEmptyString, extraLabels: tags, work: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString) })),
        serverTags: tags,
        exitTags: tags,
        relayTags: tags,
        tailscaleServices: Schema.Record(Schema.NonEmptyString, Schema.Struct({ ports: Schema.NonEmptyArray(Schema.NonEmptyString), hosts: Schema.Record(Schema.NonEmptyString, Schema.Struct({ tags, advertised: Schema.Boolean })) })),
        onePasswordVault: Schema.NonEmptyString,
        secretReferences: Schema.Struct(Struct.Record(['NIX_CACHE_R2_ACCESS_KEY', 'NX_CACHE_S3_ACCESS_KEY', 'CLOUDFLARE_DNS_TOKEN', 'NIKS3_TOKEN', 'PREVIEW_CA'], Schema.Struct({ item: Schema.NonEmptyString }))),
        nixCacheUrl: Schema.URLFromString,
        nxCacheUrl: Schema.NonEmptyString,
        ciRunners: Schema.Record(Schema.NonEmptyString, Schema.Struct({ runner: Schema.NonEmptyString, timeout: Schema.Int })),
        repositories: Schema.Record(Schema.NonEmptyString, Schema.Struct({ owner: Schema.NonEmptyString, doppler: Schema.NullOr(Schema.Struct(Struct.Record(['project', 'config'], Schema.NonEmptyString))) })),
    }),
) {
    static readonly read = read(Inventory);
    static readonly accountId = read(Schema.NonEmptyString, '.cloudflare.accountId');
    static readonly docker = read(docker, '.docker');
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inventory };
