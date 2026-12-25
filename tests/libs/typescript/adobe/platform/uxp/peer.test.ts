import { assert, it } from '@effect/vitest';
import { Containment } from '@rasm/object-model/containment';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPeer } from '@rasm/uxp/peer';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('answers alert with undefined, confirm with false, and prompt with null inside an evaluated body, reaching no host dialog', () => {
    ['alert', 'confirm', 'prompt'].forEach((name) => {
        vi.stubGlobal(name, () => {
            throw new Error(`host ${name}`);
        });
    });
    return Effect.map(UxpHost.execute(new Containment({}, {}), UxpPeer.wrapBody("return Number(alert('saved') === undefined) + Number(confirm('replace?')) * 2 + Number(prompt('name', 'untitled') === null) * 4;")), (result) => assert.deepStrictEqual(result, Option.some(5)));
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
