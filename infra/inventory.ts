import { workspaceRoot } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Effect, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Inventory extends Schema.Opaque<Inventory>()(
    Schema.Struct({
        domain: Schema.NonEmptyString,
        flakeRepository: Schema.NonEmptyString,
        cloudflare: Schema.Struct({ accountId: Schema.NonEmptyString, buckets: Schema.Struct(Struct.Record(['nixCache', 'nxCache', 'ciCache'], Schema.NonEmptyString)) }),
        chromeWebStore: Schema.Struct({ publisherId: Schema.NonEmptyString }),
        hosts: Schema.Record(Schema.NonEmptyString, Schema.Struct({ records: Schema.Struct(Struct.Record(['A', 'AAAA'], Schema.Array(Schema.NonEmptyString))), cnames: Schema.Array(Schema.NonEmptyString) })),
        selfHostedRunners: Schema.Record(Schema.NonEmptyString, Schema.Struct({ repository: Schema.NonEmptyString, tempDir: Schema.NonEmptyString })),
        serverTags: Schema.NonEmptyArray(Schema.NonEmptyString),
        tailnetServices: Schema.Record(Schema.NonEmptyString, Schema.Struct({ ports: Schema.NonEmptyArray(Schema.TemplateLiteralParser(['tcp:', Schema.Port.check(Schema.isGreaterThan(0))])), hosts: Schema.NonEmptyArray(Schema.NonEmptyString) })),
        tangPort: Schema.NonEmptyString,
        onePasswordVault: Schema.NonEmptyString,
        secretReferences: Schema.Struct(Struct.Record(['NIX_CACHE_R2_ACCESS_KEY', 'NX_CACHE_S3_ACCESS_KEY', 'CLOUDFLARE_DNS_TOKEN', 'TAILSCALE_WEBHOOK_SECRET'], Schema.Struct({ item: Schema.NonEmptyString }))),
        nxCacheUrl: Schema.NonEmptyString,
        ciRunners: Schema.JsonObject,
        repositories: Schema.Record(
            Schema.NonEmptyString,
            Schema.Struct({ doppler: Schema.Struct(Struct.Record(['project', 'config'], Schema.NonEmptyString)), environments: Schema.Record(Schema.NonEmptyString, Schema.Union([Schema.Struct({ branchPattern: Schema.NonEmptyString }), Schema.Struct({ tagPattern: Schema.NonEmptyString })])), ciCache: Schema.Boolean }),
        ),
    }),
) {
    static readonly read = run(['nix', 'eval', '--no-update-lock-file', '--inputs-from', '.', '--json', 'platform#lib.infrastructure'], { cwd: workspaceRoot }).pipe(Effect.map(Struct.get('stdout')), Effect.flatMap(Schema.decodeEffect(Schema.fromJsonString(Inventory))), Effect.cached, Effect.runSync);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Inventory };
