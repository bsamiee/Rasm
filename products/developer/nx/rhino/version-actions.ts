import { win32 } from 'node:path';
import { MSBuild } from '@rasm/nx-dotnet/msbuild';
import { versionActions } from '@rasm/nx/release/version-actions';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, flow, Predicate, Schema, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ manifests: NxWorkspace.listOf(Schema.NonEmptyString), ...Struct.Record(['name', 'source'], Schema.optionalKey(Schema.NonEmptyString)) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const readVersions = HttpClientResponse.schemaBodyJson(Schema.Array(Schema.Struct({ version: Schema.String, distributions: Schema.Array(Schema.Struct({ filename: Schema.String })) })));

const RhinoVersionActions = versionActions({ options: Options, manifests: ({ manifests }) => manifests, manifest: MSBuild.version.decode })({
    readVersion: MSBuild.version.read,
    readRegistry: ({ actions, options: { name, source } }, { file }) => {
        const filename = Predicate.isString(file) ? win32.basename(file) : undefined;
        const requested = filename?.toLowerCase();
        const url = `${(source ?? 'https://yak.rhino3d.com').replace(/(?<!\/)\/+$/v, '')}/versions/${encodeURIComponent(name ?? actions.projectGraphNode.name)}`;
        return HttpClient.HttpClient.use((client) => HttpClient.withScope(client).get(url)).pipe(
            Effect.flatMap(HttpClientResponse.matchStatus({ 404: () => Effect.succeed([]), orElse: flow(HttpClientResponse.filterStatusOk, Effect.flatMap(readVersions)) })),
            Effect.map((listed) => ({ versions: listed.filter(({ distributions }) => requested === undefined || distributions.some((dist) => dist.filename.toLowerCase() === requested)).map(Struct.get('version')), logText: [url, ...Array.fromNullishOr(filename)].join(' ') })),
        );
    },
    writeVersion: MSBuild.version.write,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default RhinoVersionActions;
