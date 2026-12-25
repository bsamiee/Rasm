import { basename } from 'node:path';
import { MSBuild } from '@rasm/nx-dotnet/msbuild';
import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, flow, Predicate, Schema, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

const ManifestOptions = Schema.Struct({ manifests: NxWorkspace.listOf(Schema.NonEmptyString), ...Struct.Record(['name', 'source'], Schema.optionalKey(Schema.NonEmptyString)) });

const YakVersions = Schema.Array(Schema.Struct({ version: Schema.String, distributions: Schema.Array(Schema.Struct({ filename: Schema.String })) }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const RhinoVersionActions = versionActions({ options: ManifestOptions, manifests: ({ manifests }) => manifests, manifest: MSBuild.version.decode })({
    readVersion: MSBuild.version.read,
    readRegistry: ({ actions, options: { name, source } }, { file }) => {
        const filename = Predicate.isString(file) ? basename(file) : undefined;
        const url = `${(source ?? 'https://yak.rhino3d.com').replace(/(?<!\/)\/+$/v, '')}/versions/${encodeURIComponent(name ?? actions.projectGraphNode.name)}`;
        return HttpClient.get(url).pipe(
            Effect.flatMap(HttpClientResponse.matchStatus({ 404: () => Effect.succeed([]), orElse: flow(HttpClientResponse.filterStatusOk, Effect.flatMap(HttpClientResponse.schemaBodyJson(YakVersions))) })),
            Effect.map((listed) => ({ versions: listed.filter(({ distributions }) => filename === undefined || distributions.some((dist) => dist.filename.toLowerCase() === filename.toLowerCase())).map(Struct.get('version')), logText: [url, ...Array.fromNullishOr(filename)].join(' ') })),
        );
    },
    writeVersion: MSBuild.version.write,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default RhinoVersionActions;
