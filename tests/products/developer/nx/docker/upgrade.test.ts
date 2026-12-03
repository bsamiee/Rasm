import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createNodes } from '@rasm/nx-docker';
import { execute } from '@rasm/nx-docker/executors/upgrade';
import { pathed, refusing, shimmed, it as workspaced } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const manifest = (service: string, sidecar = 'docker.io/library/busybox') => `{\n\t"name": "stack",\n\t"nx": {"metadata": {"docker": {"images": {"service": "${service}", "sidecar": "${sidecar}"}}}},\n\t"devDependencies": {\n\t\t"vitest": "4.1.0"\n\t}\n}\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced.extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined)).extend('rooted', { auto: true }, ({ workspace }) => workspace.write({ 'package.json': '{ "name": "root", "workspaces": ["stack"] }' }));

describe('upgrade--docker', () => {
    it.for([
        { case: 'numbers compared as numbers', service: 'docker.io/library/postgres:17.2', listed: ['17.2', '17.9', '17.10'], moved: 'docker.io/library/postgres:17.10', asked: ['docker.io/library/postgres'] },
        { case: 'tags of another count, lead, tail, or no version passed over', service: 'docker.io/library/postgres:17.2', listed: ['18', '18.1.0', 'v18.1', '18.1-alpine', 'latest', '17.3'], moved: 'docker.io/library/postgres:17.3', asked: ['docker.io/library/postgres'] },
        { case: 'a leading v', service: 'ghcr.io/acme/gateway:v2.3.1', listed: ['v2.3.1', '2.5.0', 'v2.4.0'], moved: 'ghcr.io/acme/gateway:v2.4.0', asked: ['ghcr.io/acme/gateway'] },
        { case: 'a tail after the numbers', service: 'docker.io/library/nginx:1.27.3-alpine', listed: ['1.27.3-alpine', '1.29.0', '1.29.0-alpine-slim', '1.28.0-alpine'], moved: 'docker.io/library/nginx:1.28.0-alpine', asked: ['docker.io/library/nginx'] },
        { case: 'only older and equal tags listed', service: 'docker.io/library/redis:5.1.0', listed: ['4.9.9', '5.0.12', '5.1.0'], moved: 'docker.io/library/redis:5.1.0', asked: ['docker.io/library/redis'] },
        { case: 'a registry port and a tag', service: 'localhost:5000/app:1.2.0', listed: ['1.2.0', '1.3.0'], moved: 'localhost:5000/app:1.3.0', asked: ['localhost:5000/app'] },
        { case: 'a registry port and no tag', service: 'localhost:5000/app', listed: ['5000/app', '6000/app'], moved: 'localhost:5000/app', asked: [] },
    ])('moves an image to the newest tag regctl lists in its form, rewriting no other byte, with $case: $service', async ({ service, listed, moved, asked }, { workspace }) => {
        const [file, recorded] = [join(workspace.root, 'stack/package.json'), join(workspace.root, 'asked')];
        const graph = await workspace.write({ 'stack/package.json': manifest(service) }).graph({ createNodes });
        shimmed(join(workspace.root, '.bin'), { regctl: `printf '%s\\n' "$3" >> '${recorded}'\nprintf '%s\\n' ${listed.join(' ')}` });

        const { success } = await execute({}, workspace.context(graph, 'stack', 'upgrade--docker'));

        expect({ success, text: readFileSync(file, 'utf-8'), asked: existsSync(recorded) ? readFileSync(recorded, 'utf-8').trimEnd().split('\n') : [] }).toStrictEqual({ success: true, text: manifest(moved), asked });
    });

    it('prints each move under a dry run and writes nothing', async ({ workspace, log }) => {
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2') }).graph({ createNodes });
        shimmed(join(workspace.root, '.bin'), { regctl: String.raw`printf '%s\n' 17.2 17.3` });

        const { success } = await execute({ dryRun: true }, workspace.context(graph, 'stack', 'upgrade--docker'));

        expect([success, readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8'), log.mock.calls]).toStrictEqual([true, manifest('docker.io/library/postgres:17.2'), [[expect.stringContaining('docker.io/library/postgres:17.3')]]]);
    });

    it('moves each image whose tags regctl lists and fails the run, printing the repository whose listing failed', async ({ workspace, log }) => {
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2', 'ghcr.io/acme/gone:1.0.0') }).graph({ createNodes });
        shimmed(join(workspace.root, '.bin'), { regctl: `if [ "$3" = ghcr.io/acme/gone ]; then echo unauthorized >&2; exit 1; fi\nprintf '%s\\n' 17.2 17.3` });

        const { success } = await execute({}, workspace.context(graph, 'stack', 'upgrade--docker'));

        expect([success, readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8')]).toStrictEqual([false, manifest('docker.io/library/postgres:17.3', 'ghcr.io/acme/gone:1.0.0')]);
        expect(log.mock.calls).toContainEqual([expect.stringContaining('ghcr.io/acme/gone')]);
    });

    it.for(refusing('regctl'))('fails the run and writes nothing with $case of regctl', async ({ scripts }, { workspace }) => {
        const graph = await workspace.write({ 'stack/package.json': manifest('docker.io/library/postgres:17.2') }).graph({ createNodes });
        pathed(join(workspace.root, '.bin'), scripts);

        const { success } = await execute({}, workspace.context(graph, 'stack', 'upgrade--docker'));

        expect([success, readFileSync(join(workspace.root, 'stack/package.json'), 'utf-8')]).toStrictEqual([false, manifest('docker.io/library/postgres:17.2')]);
    });
});
