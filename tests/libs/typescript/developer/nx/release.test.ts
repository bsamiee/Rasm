import { Release } from '@rasm/nx/release';
import { DateTime, Option, SemVer } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseVersion = (raw: string) => SemVer.parse(raw).pipe(Option.getSuccess, Option.getOrThrow);
const utc = (iso: string) => DateTime.makeUnsafe(iso);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('selectNewest', () => {
    it('picks the highest release including valid newer prereleases while ignoring commit-hash and stale prereleases', () => {
        const current = parseVersion('1.0.0');
        const picked = Release.selectNewest(current, [
            { version: parseVersion('1.0.0'), published: utc('2026-06-01T00:00:00Z') },
            { version: parseVersion('1.1.0-g1a2b3c4'), published: utc('2026-07-01T00:00:00Z') },
            { version: parseVersion('1.2.0-alpha.1'), published: utc('2026-05-01T00:00:00Z') },
            { version: parseVersion('1.1.0-rc.1'), published: utc('2026-06-15T00:00:00Z') },
            { version: parseVersion('1.0.5'), published: utc('2026-06-10T00:00:00Z') },
        ]);

        expect(Option.map(picked, ({ version }) => SemVer.format(version))).toStrictEqual(Option.some('1.1.0-rc.1'));
    });
});
