import { basename } from 'node:path';
import DotnetVersionActions from '@rasm/nx-dotnet/version-actions';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Effect, flow, Option, Predicate, Schema, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [MODELS] --------------------------------------------------------------------------

class ManifestOptions extends Schema.Opaque<ManifestOptions>()(Schema.Struct({ manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))), ...Struct.Record(['name', 'source'], Schema.optionalKey(Schema.NonEmptyString)) })) {}

const YakVersions = Schema.Array(Schema.Struct({ version: Schema.String, distributions: Schema.Array(Schema.Struct({ filename: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const RhinoVersionActions: versionActions['Class'] = versionActions({ options: ManifestOptions, manifests: (_, { manifests }) => manifests, decode: DotnetVersionActions.decode })({
    readVersion: DotnetVersionActions.readVersion,
    readRegistry: ({ actions, options: { name, source } }, { file }) => {
        const archive = Option.liftPredicate(file, Predicate.isString).pipe(Option.filter(String.isNonEmpty));
        const url = `${(source ?? 'https://yak.rhino3d.com').replace(/(?<!\/)\/+$/v, '')}/versions/${encodeURIComponent(name ?? actions.projectGraphNode.name)}`;
        return HttpClient.get(url).pipe(
            Effect.flatMap(HttpClientResponse.matchStatus({ 404: () => Effect.succeed([]), orElse: flow(HttpClientResponse.filterStatusOk, Effect.flatMap(HttpClientResponse.schemaBodyJson(YakVersions))) })),
            Effect.map((listed) =>
                archive.pipe(
                    Option.map((path) => basename(path.replaceAll('\\', '/'))),
                    Option.match({
                        onNone: () => Release.latestSemver(Array.map(listed, Struct.get('version')), url),
                        onSome: (filename) =>
                            Array.findFirst(listed, ({ distributions }) => distributions.some((dist) => dist.filename.toLowerCase() === filename.toLowerCase())).pipe(
                                Option.map(({ version }) => ({ currentVersion: version, logText: `${url} (${filename})` })),
                                Option.getOrNull,
                            ),
                    }),
                ),
            ),
        );
    },
    writeVersion: DotnetVersionActions.writeVersion,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default RhinoVersionActions;
