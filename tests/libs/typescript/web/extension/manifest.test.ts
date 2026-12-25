import { assert, describe, it } from '@effect/vitest';
import { ExtensionManifest } from '@rasm/web-extension/manifest';
import { Option, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe(ExtensionManifest, () => {
    it.each(['1', '1.0', '2.10.2', '3.1.2.4567', '0.1.0.0', '65535.65535.65535.65535'])('accepts version %s', (version) => {
        assert.deepStrictEqual(
            Option.map(Schema.decodeOption(ExtensionManifest)({ manifest_version: 3, version }), ({ version: read }) => read),
            Option.some(version),
        );
    });

    it.each(['', '1.', '1.0-beta', '1.2.3.4.5', '65536', '1.65536', '032', '1.01', '0', '0.0.0.0'])('refuses version %j', (version) => {
        assert.deepStrictEqual(Schema.decodeOption(ExtensionManifest)({ manifest_version: 3, version }), Option.none());
    });

    it.each([
        { left: '1.2.0', right: '1.1.9.9999', order: 1 },
        { left: '1.1', right: '1.1.9.9999', order: -1 },
        { left: '1.10', right: '1.9', order: 1 },
        { left: '1.0', right: '1', order: 0 },
    ])('orders $left against $right as $order', ({ left, right, order }) => {
        assert.deepStrictEqual([ExtensionManifest.versionOrder(left, right), ExtensionManifest.versionOrder(right, left)], [order, -order + 0]);
    });

    it.each([
        { manifest: { manifest_version: 3 as const, version: '1.0.0.4', version_name: '1.0 beta' }, displayVersion: '1.0 beta' },
        { manifest: { manifest_version: 3 as const, version: '1.0.0.4' }, displayVersion: '1.0.0.4' },
    ])('displays $manifest as $displayVersion', ({ manifest, displayVersion }) => {
        assert.strictEqual(Schema.decodeSync(ExtensionManifest)(manifest).displayVersion, displayVersion);
    });
});
