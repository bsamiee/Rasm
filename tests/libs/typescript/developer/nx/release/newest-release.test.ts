import { newestRelease } from '@rasm/nx/release/newest-release';
import { DateTime, Option, Record, SemVer } from 'effect';
import { expect, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseVersion = (raw: string) => SemVer.parse(raw).pipe(Option.getSuccess, Option.getOrThrow);

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { case: 'a later release', published: { '1.0.0': '2026-06-01', '1.0.5': '2026-06-10' }, newest: '1.0.5' },
    { case: 'a higher version published before a lower version', published: { '1.10.0': '2026-06-07', '1.0.0': '2026-06-01', '1.9.0': '2026-06-20' }, newest: '1.10.0' },
    { case: 'a higher prerelease published after the current release', published: { '1.0.0': '2026-06-01', '1.0.5': '2026-06-10', '1.1.0-rc.1': '2026-06-15' }, newest: '1.1.0-rc.1' },
    { case: 'a higher prerelease published before the current release', published: { '1.0.0': '2026-06-01', '1.2.0-alpha.1': '2026-05-01' }, newest: undefined },
    { case: 'a prerelease built from a commit', published: { '1.0.0': '2026-06-01', '1.1.0-g1a2b3c4': '2026-07-01' }, newest: undefined },
    { case: 'a prerelease while the current release was never published', published: { '1.1.0-rc.1': '2026-06-15' }, newest: '1.1.0-rc.1' },
    { case: 'the current and older releases alone', published: { '1.0.0': '2026-06-01', '0.9.0': '2026-06-02' }, newest: undefined },
    { case: 'no release', published: {}, newest: undefined },
])('moves 1.0.0 to $newest given $case', ({ published, newest }) => {
    const releases = Record.toEntries<string, string>(published).map(([version, publishedAt]) => ({ version: parseVersion(version), published: DateTime.makeUnsafe(publishedAt) }));

    const selected = newestRelease(releases, parseVersion('1.0.0'));

    expect(Option.map(selected, ({ version }) => SemVer.format(version))).toStrictEqual(Option.fromUndefinedOr(newest));
});
