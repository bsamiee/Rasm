import { expect, it } from '@effect/vitest';
import { Portfolio } from '@rasm/portfolio/model/portfolio';
import { Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it('omits blank fields and trims titles at both boundaries while preserving interior whitespace', () => {
    const id = Portfolio.Entry.fields.id.make('0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d');
    const fields = { name: ' Studio Rasm ', introduction: '\n\t', entries: [{ id, kind: 'study', title: ' Timber  Joints ', location: '\u00A0' }] } as const;
    const expected = { name: 'Studio Rasm', entries: [{ id, kind: 'study', title: 'Timber  Joints', compositions: [] }] };

    expect(Schema.decodeSync(Portfolio.Data)({ portfolio: fields, assets: {} }).portfolio).toStrictEqual(expected);
    expect(Schema.encodeSync(Portfolio)(Portfolio.make({ ...fields, entries: fields.entries.map((entry) => Portfolio.Entry.make(entry)) }))).toStrictEqual(expected);
});
