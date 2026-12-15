import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import docker from '@rasm/nx-docker';
import { upgradeImages } from '@rasm/nx-docker/executors/upgrade/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema } from 'effect';
import { describe, expect, vi } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIGEST = 'sha256:d1';
const Upgrade = Schema.Struct({ commands: Schema.Tuple([Schema.Struct({ executor: Schema.Literal('@rasm/nx-docker:upgrade'), options: Schema.Record(Schema.String, Schema.Unknown) })]) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (service: string, { sidecar = 'docker.io/library/busybox', vitest = '4.1.0' } = {}) => `{\n\t"name": "stack",\n\t"nx": {"metadata": {"docker": {"images": {"service": "${service}", "sidecar": "${sidecar}"}}}},\n\t"devDependencies": {\n\t\t"vitest": "${vitest}"\n\t}\n}\n`;
const regctl = (listing: string, { recorded = '/dev/null', before = '' } = {}) => `if [ "$2" = digest ]; then printf '%s\\n' "$3" >> '${recorded}'; echo ${DIGEST}; exit; fi\n${before}\nprintf '%s %s\\n' "$3" "$5" >> '${recorded}'\n${listing}`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('rooted', { auto: true }, ({ workspace }) => workspace.write({ 'nx.json': '{}', 'package.json': '{ "name": "root", "workspaces": ["stack"] }' }))
    .extend('upgraded', ({ workspace }) => (task: Parameters<typeof workspace.context>[0], overrides: { readonly dryRun?: boolean } = {}) => {
        const {
            commands: [step],
        } = Schema.decodeUnknownSync(Upgrade)(task.graph.nodes[task.project]?.data.targets?.[task.target]?.options);
        return upgradeImages({ ...step.options, ...overrides }, workspace.context(task));
    });

describe('docker upgrade', () => {
    test.for([
        { case: 'numbers compared as numbers', service: 'docker.io/library/postgres:17.2', listed: ['17.2', '17.9', '17.10'], moved: 'docker.io/library/postgres:17.10', asked: [String.raw`docker.io/library/postgres [0-9]+\.[0-9]+`] },
        {
            case: 'base OS suffix moved with the version',
            service: 'postgres:19.0-alpine3.24@sha256:0123456789abcdef',
            listed: ['19.0-alpine3.24', '19.0-alpine3.25', '19.1-alpine3.24', '19.1-alpine3.25'],
            moved: `postgres:19.1-alpine3.25@${DIGEST}`,
            asked: [String.raw`postgres [0-9]+\.[0-9]+\x2dalpine[0-9]+\.[0-9]+`, 'postgres:19.1-alpine3.25'],
        },
        { case: 'leading v', service: 'ghcr.io/acme/gateway:v2.3.1', listed: ['v2.3.1', 'v2.4.0'], moved: 'ghcr.io/acme/gateway:v2.4.0', asked: [String.raw`ghcr.io/acme/gateway \x76[0-9]+\.[0-9]+\.[0-9]+`] },
        { case: 'registry port and tag', service: 'localhost:5000/app:1.2.0', listed: ['1.2.0', '1.3.0'], moved: 'localhost:5000/app:1.3.0', asked: [String.raw`localhost:5000/app [0-9]+\.[0-9]+\.[0-9]+`] },
        { case: 'digest moved with its tag', service: 'docker.io/library/postgres:17.2@sha256:0123456789abcdef', listed: ['17.2', '17.3'], moved: `docker.io/library/postgres:17.3@${DIGEST}`, asked: [String.raw`docker.io/library/postgres [0-9]+\.[0-9]+`, 'docker.io/library/postgres:17.3'] },
        { case: 'digest of the newest tag refreshed', service: 'debian:13.8-slim@sha256:0123456789abcdef', listed: ['13.8-slim'], moved: `debian:13.8-slim@${DIGEST}`, asked: [String.raw`debian [0-9]+\.[0-9]+\x2dslim`, 'debian:13.8-slim'] },
        { case: 'registry port and no tag', service: 'localhost:5000/app', listed: ['5000/app', '6000/app'], moved: 'localhost:5000/app', asked: [] },
    ])('moves an image to the newest tag regctl lists in its form and a pinned digest with it, rewriting no other byte, with $case: $service', async ({ service, listed, moved, asked }, { workspace, upgraded }) => {
        const file = join(workspace.root, 'stack/package.json');
        const recorded = join(workspace.root, 'asked');
        const graph = await workspace.write({ 'stack/package.json': manifest(service), asked: '' }).graph(docker);
        Workspace.prependPath(join(workspace.root, '.bin'), { regctl: regctl(`printf '%s\\n' ${listed.join(' ')}`, { recorded }) });

        await upgraded({ graph, project: 'stack', target: 'upgrade' });
        const steps: unknown = graph.nodes['stack']?.data.targets?.['upgrade']?.options;

        expect({
            target: graph.nodes['stack']?.data.targets?.['upgrade']?.executor,
            steps,
            text: readFileSync(file, 'utf-8'),
            asked: readFileSync(recorded, 'utf-8').split('\n').slice(0, -1),
        }).toStrictEqual({
            target: '@rasm/nx:upgrade',
            steps: { commands: [{ executor: '@rasm/nx-docker:upgrade', options: { manifest: 'stack/package.json', dockerfiles: [] } }] },
            text: manifest(moved),
            asked,
        });
    });

    test('prints each move under a dry run and writes nothing', async ({ workspace, log, upgraded }) => {
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2') }).graph(docker);
        Workspace.prependPath(join(workspace.root, '.bin'), { regctl: regctl(String.raw`printf '%s\n' 17.2 17.3`) });

        await upgraded({ graph, project: 'stack', target: 'upgrade' }, { dryRun: true });

        expect([readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8'), log.mock.calls]).toStrictEqual([manifest('docker.io/library/postgres:17.2'), [[expect.stringContaining('docker.io/library/postgres:17.3')]]]);
    });

    test('keeps what another upgrade writes to the package.json while regctl lists tags', async ({ workspace, upgraded }) => {
        const file = join(workspace.root, 'stack/package.json');
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2') }).graph(docker);
        workspace.write({ upgraded: manifest('docker.io/library/postgres:17.2', { vitest: '5.0.0' }) });
        Workspace.prependPath(join(workspace.root, '.bin'), { regctl: regctl(String.raw`printf '%s\n' 17.2 17.3`, { before: `cp '${join(workspace.root, 'upgraded')}' '${file}'` }) });

        await upgraded({ graph, project: 'stack', target: 'upgrade' });

        expect(readFileSync(file, 'utf-8')).toBe(manifest('docker.io/library/postgres:17.3', { vitest: '5.0.0' }));
    });

    test('moves each image whose tags regctl lists and fails the run, naming the repository whose listing failed', async ({ workspace, upgraded }) => {
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2', { sidecar: 'ghcr.io/acme/gone:1.0.0' }) }).graph(docker);
        Workspace.prependPath(join(workspace.root, '.bin'), { regctl: regctl(String.raw`printf '%s\n' 17.2 17.3`, { before: 'if [ "$3" = ghcr.io/acme/gone ]; then echo unauthorized >&2; exit 1; fi' }) });

        await expect(upgraded({ graph, project: 'stack', target: 'upgrade' })).rejects.toThrow(/ghcr\.io\/acme\/gone .*unauthorized/u);

        expect(readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8')).toBe(manifest('docker.io/library/postgres:17.3', { sidecar: 'ghcr.io/acme/gone:1.0.0' }));
    });

    test('moves Dockerfile FROM pins and their pinned digests while skipping stages, scratch, and ARG interpolations, handles escaped trailing backslashes and CRLF regctl output, and honors a custom upgrade target name', async ({ workspace, upgraded }) => {
        const dockerfile = [
            '# syntax=docker/dockerfile:1',
            'FROM --platform=linux/amd64 alpine:3.24 AS builder',
            String.raw`ENV ESCAPED=foo\\`,
            'FROM alpine:3.24 AS tools',
            'RUN apk add --no-cache openssh',
            'FROM builder AS runner',
            'FROM scratch',
            'FROM alpine:${ALPINE_VERSION}',
            'FROM alpine:3.24@sha256:0123456789abcdef',
            '',
        ].join('\n');
        const graph = await workspace
            .write({
                'stack/package.json': manifest('docker.io/library/postgres:17.2'),
                'stack/Dockerfile': dockerfile,
                'docker-only/project.json': '{"name":"docker-only"}',
                'docker-only/Dockerfile': 'FROM alpine:3.24\nRUN true\n',
            })
            .graph(docker);
        const renamed = await workspace.graph(docker, { upgradeTargetName: 'bump' });
        Workspace.prependPath(join(workspace.root, '.bin'), {
            regctl: regctl(String.raw`if [ "$3" = alpine ]; then printf '%s\r\n' 3.24 3.25; else printf '%s\r\n' 17.2 17.3; fi`),
        });

        const dry = await upgraded({ graph, project: 'stack', target: 'upgrade' }, { dryRun: true });
        const unchanged = readFileSync(join(workspace.root, 'stack/Dockerfile'), 'utf-8');

        const applied = await upgraded({ graph, project: 'stack', target: 'upgrade' });
        const dockerfileOnly = await upgraded({ graph, project: 'docker-only', target: 'upgrade' });

        expect({
            flags: [dry.success, unchanged === dockerfile, applied.success, dockerfileOnly.success],
            manifest: readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8'),
            dockerfile: readFileSync(join(workspace.root, 'stack/Dockerfile'), 'utf-8'),
            dockerfileOnly: readFileSync(join(workspace.root, 'docker-only/Dockerfile'), 'utf-8'),
            technologies: graph.nodes['stack']?.data.targets?.['upgrade']?.metadata?.technologies,
            renamedTargets: [renamed.nodes['stack']?.data.targets?.['bump']?.options, renamed.nodes['stack']?.data.targets?.['upgrade']],
        }).toStrictEqual({
            flags: [true, true, true, true],
            manifest: manifest('docker.io/library/postgres:17.3'),
            dockerfile: dockerfile.replaceAll('alpine:3.24 AS', 'alpine:3.25 AS').replace('alpine:3.24@sha256:0123456789abcdef', `alpine:3.25@${DIGEST}`),
            dockerfileOnly: 'FROM alpine:3.25\nRUN true\n',
            technologies: undefined,
            renamedTargets: [{ commands: [{ executor: '@rasm/nx-docker:upgrade', options: { manifest: 'stack/package.json', dockerfiles: ['stack/Dockerfile'] } }] }, undefined],
        });
    });
});
