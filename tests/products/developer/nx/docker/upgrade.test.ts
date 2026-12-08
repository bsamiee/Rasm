import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import docker from '@rasm/nx-docker';
import { upgradeDocker } from '@rasm/nx-docker/executors/upgrade';
import * as nx from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { describe, expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (service: string, { sidecar = 'docker.io/library/busybox', vitest = '4.1.0' } = {}) => `{\n\t"name": "stack",\n\t"nx": {"metadata": {"docker": {"images": {"service": "${service}", "sidecar": "${sidecar}"}}}},\n\t"devDependencies": {\n\t\t"vitest": "${vitest}"\n\t}\n}\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = nx.it.extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined)).extend('rooted', { auto: true }, ({ workspace }) => workspace.write({ 'package.json': '{ "name": "root", "workspaces": ["stack"] }' }));

describe('docker upgrade', () => {
    it.for([
        { case: 'numbers compared as numbers', service: 'docker.io/library/postgres:17.2', listed: ['17.2', '17.9', '17.10'], moved: 'docker.io/library/postgres:17.10', asked: ['docker.io/library/postgres'] },
        { case: 'tags of another count, lead, tail, or no version passed over', service: 'docker.io/library/postgres:17.2', listed: ['18', '18.1.0', 'v18.1', '18.1-alpine', 'latest', '17.3'], moved: 'docker.io/library/postgres:17.3', asked: ['docker.io/library/postgres'] },
        { case: 'a leading v', service: 'ghcr.io/acme/gateway:v2.3.1', listed: ['v2.3.1', '2.5.0', 'v2.4.0'], moved: 'ghcr.io/acme/gateway:v2.4.0', asked: ['ghcr.io/acme/gateway'] },
        { case: 'a tail after the numbers', service: 'docker.io/library/nginx:1.27.3-alpine', listed: ['1.27.3-alpine', '1.29.0', '1.29.0-alpine-slim', '1.28.0-alpine'], moved: 'docker.io/library/nginx:1.28.0-alpine', asked: ['docker.io/library/nginx'] },
        { case: 'only older and equal tags listed', service: 'docker.io/library/redis:5.1.0', listed: ['4.9.9', '5.0.12', '5.1.0'], moved: 'docker.io/library/redis:5.1.0', asked: ['docker.io/library/redis'] },
        { case: 'a registry port and a tag', service: 'localhost:5000/app:1.2.0', listed: ['1.2.0', '1.3.0'], moved: 'localhost:5000/app:1.3.0', asked: ['localhost:5000/app'] },
        { case: 'a digest', service: 'docker.io/library/postgres:17.2@sha256:0123456789abcdef', listed: ['17.2', '17.3'], moved: 'docker.io/library/postgres:17.2@sha256:0123456789abcdef', asked: [] },
        { case: 'a registry port and no tag', service: 'localhost:5000/app', listed: ['5000/app', '6000/app'], moved: 'localhost:5000/app', asked: [] },
    ])('moves an image to the newest tag regctl lists in its form, rewriting no other byte, with $case: $service', async ({ service, listed, moved, asked }, { workspace }) => {
        const [file, recorded] = [join(workspace.root, 'stack/package.json'), join(workspace.root, 'asked')];
        const graph = await workspace.write({ 'stack/package.json': manifest(service) }).graph(docker);
        Workspace.prependPath(join(workspace.root, '.bin'), { regctl: `printf '%s\\n' "$3" >> '${recorded}'\nprintf '%s\\n' ${listed.join(' ')} | grep -Ex -- "$5"` });

        await workspace.execute(upgradeDocker, { graph, project: 'stack', target: 'upgrade--docker' });

        expect({
            target: graph.nodes['stack']?.data.targets?.['upgrade--docker']?.executor,
            aggregate: graph.nodes['stack']?.data.targets?.['upgrade']?.executor,
            text: readFileSync(file, 'utf-8'),
            asked: existsSync(recorded) ? readFileSync(recorded, 'utf-8').trimEnd().split('\n') : [],
        }).toStrictEqual({
            target: '@rasm/nx-docker:upgrade',
            aggregate: 'nx:noop',
            text: manifest(moved),
            asked,
        });
    });

    it('prints each move under a dry run and writes nothing', async ({ workspace, log }) => {
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2') }).graph(docker);
        Workspace.prependPath(join(workspace.root, '.bin'), { regctl: String.raw`printf '%s\n' 17.2 17.3` });

        await workspace.execute(upgradeDocker, { graph, project: 'stack', target: 'upgrade--docker' }, { dryRun: true });

        expect([readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8'), log.mock.calls]).toStrictEqual([manifest('docker.io/library/postgres:17.2'), [[expect.stringContaining('docker.io/library/postgres:17.3')]]]);
    });

    it('keeps what another upgrade writes to the package.json while regctl lists tags', async ({ workspace }) => {
        const file = join(workspace.root, 'stack/package.json');
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2') }).graph(docker);
        workspace.write({ upgraded: manifest('docker.io/library/postgres:17.2', { vitest: '5.0.0' }) });
        Workspace.prependPath(join(workspace.root, '.bin'), { regctl: `cp '${join(workspace.root, 'upgraded')}' '${file}'\nprintf '%s\\n' 17.2 17.3` });

        await workspace.execute(upgradeDocker, { graph, project: 'stack', target: 'upgrade--docker' });

        expect(readFileSync(file, 'utf-8')).toBe(manifest('docker.io/library/postgres:17.3', { vitest: '5.0.0' }));
    });

    it('moves each image whose tags regctl lists and fails the run, naming the repository whose listing failed', async ({ workspace }) => {
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2', { sidecar: 'ghcr.io/acme/gone:1.0.0' }) }).graph(docker);
        Workspace.prependPath(join(workspace.root, '.bin'), { regctl: `if [ "$3" = ghcr.io/acme/gone ]; then echo unauthorized >&2; exit 1; fi\nprintf '%s\\n' 17.2 17.3` });

        await expect(workspace.execute(upgradeDocker, { graph, project: 'stack', target: 'upgrade--docker' })).rejects.toThrow(/ghcr\.io\/acme\/gone .*unauthorized/u);

        expect(readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8')).toBe(manifest('docker.io/library/postgres:17.3', { sidecar: 'ghcr.io/acme/gone:1.0.0' }));
    });

    it.for([
        { case: 'a missing executable', scripts: {} },
        { case: 'a non-zero exit', scripts: { regctl: 'echo refused >&2\nexit 3' } },
    ])('fails the run and writes nothing with $case of regctl', async ({ scripts }, { workspace }) => {
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2') }).graph(docker);
        Workspace.replacePath(join(workspace.root, '.bin'), scripts);

        await expect(workspace.execute(upgradeDocker, { graph, project: 'stack', target: 'upgrade--docker' })).rejects.toThrow('regctl');

        expect(readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8')).toBe(manifest('docker.io/library/postgres:17.2'));
    });

    it('moves Dockerfile FROM pins while skipping stages, scratch, ARG interpolations, and digests, handles escaped trailing backslashes and CRLF regctl output, and honors custom upgrade target names', async ({ workspace }) => {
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
        const renamed = await workspace.graph(docker, { upgradeDockerTargetName: 'upgrade--containers', upgradeTargetName: 'bump' });
        Workspace.prependPath(join(workspace.root, '.bin'), {
            regctl: String.raw`if [ "$3" = alpine ]; then printf '%s\r\n' 3.24 3.25; else printf '%s\r\n' 17.2 17.3; fi`,
        });

        const dry = await workspace.execute(upgradeDocker, { graph, project: 'stack', target: 'upgrade--docker' }, { dryRun: true });
        const unchanged = readFileSync(join(workspace.root, 'stack/Dockerfile'), 'utf-8');

        const applied = await workspace.execute(upgradeDocker, { graph, project: 'stack', target: 'upgrade--docker' });
        const solo = await workspace.execute(upgradeDocker, { graph, project: 'docker-only', target: 'upgrade--docker' });

        expect({
            flags: [dry.success, unchanged === dockerfile, applied.success, solo.success],
            manifest: readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8'),
            dockerfile: readFileSync(join(workspace.root, 'stack/Dockerfile'), 'utf-8'),
            solo: readFileSync(join(workspace.root, 'docker-only/Dockerfile'), 'utf-8'),
            technologies: [graph.nodes['stack']?.data.targets?.['upgrade--docker']?.metadata?.technologies, graph.nodes['stack']?.data.targets?.['upgrade']?.metadata?.technologies],
            renamedTargets: [renamed.nodes['stack']?.data.targets?.['upgrade--containers']?.executor, renamed.nodes['stack']?.data.targets?.['bump']?.executor, renamed.nodes['stack']?.data.targets?.['upgrade']],
        }).toStrictEqual({
            flags: [true, true, true, true],
            manifest: manifest('docker.io/library/postgres:17.3'),
            dockerfile: dockerfile.replace('FROM --platform=linux/amd64 alpine:3.24 AS builder', 'FROM --platform=linux/amd64 alpine:3.25 AS builder').replace('FROM alpine:3.24 AS tools', 'FROM alpine:3.25 AS tools'),
            solo: 'FROM alpine:3.25\nRUN true\n',
            technologies: [undefined, undefined],
            renamedTargets: ['@rasm/nx-docker:upgrade', 'nx:noop', undefined],
        });
    });
});
