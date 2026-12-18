import { assert, it } from '@effect/vitest';
import { Containment } from '@rasm/object-model/containment';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('answers alert with undefined, confirm with false, and prompt with null inside an evaluated body, reaching no host dialog', () => {
    ['alert', 'confirm', 'prompt'].forEach((name) => {
        vi.stubGlobal(name, () => {
            throw new Error(`host ${name}`);
        });
    });
    return Effect.map(UxpHost.execute(new Containment({}, {}), UxpPeer.Evaluate.wrapBody("return Number(alert('saved') === undefined) + Number(confirm('replace?')) * 2 + Number(prompt('name', 'untitled') === null) * 4;", false)), (result) => assert.deepStrictEqual(result, Option.some(5)));
});

it.each([
    { actual: 'Photoshop Beta', expected: false },
    { actual: new URL('file:///Applications/Photoshop.app/'), expected: true },
])('matches an application by its exact name or bundle URL: $actual', ({ actual, expected }) => {
    assert.strictEqual(UxpPeer.runsIn({ url: new URL('file:///Applications/Photoshop.app/'), name: 'Photoshop' })({ application: actual }), expected);
});

it('keys each peer apart by its application and plugin', () => {
    const photoshop = new URL('file:///Applications/Photoshop.app/');
    const keys = [UxpPeer.make({ application: photoshop, plugin: 'app.fixture' }), UxpPeer.make({ application: photoshop, plugin: 'app.other' }), UxpPeer.make({ application: new URL('file:///Applications/InDesign.app/'), plugin: 'app.fixture' }), UxpPeer.make({ application: 'Photoshop', plugin: 'app.fixture' })].map(
        UxpPeer.listener().key,
    );
    assert.strictEqual(new Set(keys).size, keys.length);
});

it.each([
    { body: '\n   \nconst title = "Plan";\nreturn title;', label: 'Run const title = "Plan";' },
    { body: '\n \t', label: 'Run script' },
])('labels a script by its first nonblank line: $label', ({ body, label }) => {
    assert.strictEqual(UxpPeer.Evaluate.formatLabel(body), label);
});
