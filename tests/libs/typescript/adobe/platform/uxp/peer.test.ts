import { assert, describe, it } from '@effect/vitest';
import { UxpPeer } from '@rasm/uxp/peer';

// --- [FIXTURES] ------------------------------------------------------------------------

const PHOTOSHOP = { url: new URL('file:///Applications/Photoshop.app/'), name: 'Photoshop' };
const INDESIGN = new URL('file:///Applications/InDesign.app/');

// --- [TESTS] ---------------------------------------------------------------------------

describe(UxpPeer, () => {
    it.each([
        { application: new URL(PHOTOSHOP.url), expected: true },
        { application: INDESIGN, expected: false },
        { application: 'Photoshop', expected: true },
        { application: 'Photoshop Beta', expected: false },
    ])('answers $expected to a peer in $application running in Photoshop, by its whole bundle URL or name', ({ application, expected }) => {
        assert.strictEqual(UxpPeer.runsIn(PHOTOSHOP)(UxpPeer.make({ application, plugin: 'app.fixture' })), expected);
    });

    it('keys each peer apart by its application and plugin', () => {
        const peers = [
            { application: PHOTOSHOP.url, plugin: 'app.fixture' },
            { application: PHOTOSHOP.url, plugin: 'app.other' },
            { application: INDESIGN, plugin: 'app.fixture' },
            { application: PHOTOSHOP.name, plugin: 'app.fixture' },
        ].map((peer) => UxpPeer.make(peer).key);
        assert.lengthOf(new Set(peers), peers.length);
    });
});
