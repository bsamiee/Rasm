import { posix } from 'node:path';
import { MSBuild } from '@rasm/nx-dotnet/msbuild';
import { Release } from '@rasm/nx/release';
import { versionActions } from '@rasm/nx/version-actions';
import { Array, Effect, flow, Option, Predicate, Schema, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

const ManifestOptions = Schema.Struct({ manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))), ...Struct.Record(['name', 'source'], Schema.optionalKey(Schema.NonEmptyString)) });

const YakVersions = Schema.Array(Schema.Struct({ version: Schema.String, distributions: Schema.Array(Schema.Struct({ filename: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const RhinoVersionActions: versionActions['Class'] = versionActions({ options: ManifestOptions, manifests: (_, { manifests }) => manifests, decode: MSBuild.version.decode })({
    readVersion: MSBuild.version.read,
    readRegistry: ({ actions, options: { name, source } }, { file }) => {
        const filename = Predicate.isString(file) && String.isNonEmpty(file) ? posix.basename(file.replaceAll('\\', '/')) : undefined;
        const url = `${(source ?? 'https://yak.rhino3d.com').replace(/(?<!\/)\/+$/v, '')}/versions/${encodeURIComponent(name ?? actions.projectGraphNode.name)}`;
        return HttpClient.get(url).pipe(
            Effect.flatMap(HttpClientResponse.matchStatus({ 404: () => Effect.succeed([]), orElse: flow(HttpClientResponse.filterStatusOk, Effect.flatMap(HttpClientResponse.schemaBodyJson(YakVersions))) })),
            Effect.map((listed) =>
                filename === undefined
                    ? Release.latestSemver(Array.map(listed, Struct.get('version')), url)
                    : Array.findFirst(listed, ({ distributions }) => distributions.some((dist) => dist.filename.toLowerCase() === filename.toLowerCase())).pipe(
                          Option.map(({ version }) => ({ currentVersion: version, logText: `${url} (${filename})` })),
                          Option.getOrNull,
                      ),
            ),
        );
    },
    writeVersion: MSBuild.version.write,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default RhinoVersionActions;
