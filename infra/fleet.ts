import { workspaceRoot } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { Effect, Schema, Struct } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Fleet extends Schema.Opaque<Fleet>()(
    Schema.Struct({
        domain: Schema.NonEmptyString,
        platform: Schema.NonEmptyString,
        cloudflare: Schema.Struct({ accountId: Schema.NonEmptyString, buckets: Schema.Struct(Struct.Record(['nixCache', 'nxCache', 'ciCache'], Schema.NonEmptyString)) }),
        chromeWebStore: Schema.Struct({ publisherId: Schema.NonEmptyString }),
        hosts: Schema.Record(Schema.NonEmptyString, Schema.Struct({ records: Schema.Struct(Struct.Record(['A', 'AAAA'], Schema.Array(Schema.NonEmptyString))), cnames: Schema.Array(Schema.NonEmptyString) })),
        runners: Schema.Record(Schema.NonEmptyString, Schema.Struct({ repository: Schema.NonEmptyString, tempDir: Schema.NonEmptyString })),
        serverTags: Schema.NonEmptyArray(Schema.NonEmptyString),
        tokenVault: Schema.NonEmptyString,
        secrets: Schema.Struct(Struct.Record(['NIX_CACHE_R2_ACCESS_KEY', 'NX_CACHE_S3_ACCESS_KEY', 'CLOUDFLARE_DNS_TOKEN', 'TAILSCALE_WEBHOOK_SECRET'], Schema.Struct({ item: Schema.NonEmptyString }))),
        nxCache: Schema.NonEmptyString,
        ciRunners: Schema.JsonObject,
        repositories: Schema.Record(
            Schema.NonEmptyString,
            Schema.Struct({
                doppler: Schema.Struct(Struct.Record(['project', 'config'], Schema.NonEmptyString)),
                environments: Schema.Record(Schema.NonEmptyString, Schema.Union([Schema.Struct({ branchPattern: Schema.NonEmptyString }), Schema.Struct({ tagPattern: Schema.NonEmptyString })])),
                ciCache: Schema.Boolean,
            }),
        ),
    }),
) {
    static readonly read = run(['nix', 'eval', '--no-update-lock-file', '--inputs-from', '.', '--json', 'platform#lib.infrastructure'], { cwd: workspaceRoot }).pipe(Effect.map(Struct.get('stdout')), Effect.flatMap(Schema.decodeEffect(Schema.fromJsonString(Fleet))), Effect.cached, Effect.runSync);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fleet };
