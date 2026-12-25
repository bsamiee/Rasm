import { assert, it } from '@effect/vitest';
import { UxpPeer } from '@rasm/uxp/peer';

// --- [TESTS] ---------------------------------------------------------------------------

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
