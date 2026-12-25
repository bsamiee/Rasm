import { assert, it } from '@effect/vitest';
import { ThemeDocument } from '@rasm/web-ui/appearance/theme-document';
import { Record, Result } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const paper = ThemeDocument.make({ id: 'paper', name: 'Paper', rules: { measure: 60, radius: { control: 0.25, popup: 0.25 } } });

const childTheme = ThemeDocument.make({ id: 'ink', name: 'Ink', parent: 'paper', rules: { radius: { popup: 1 } } });

// --- [TESTS] ---------------------------------------------------------------------------

it('gives a theme what its parents and the site state, field by field, and names what stands in the way of another', () => {
    const lost = ThemeDocument.make({ id: 'lost', name: 'Lost', parent: 'gone', rules: {} });
    const first = ThemeDocument.make({ id: 'first', name: 'First', parent: 'second', rules: {} });
    const second = ThemeDocument.make({ id: 'second', name: 'Second', parent: 'first', rules: {} });
    const invalidTheme = ThemeDocument.make({ id: 'broken', name: 'Broken', rules: { measure: 'wide' } });
    const themes = ThemeDocument.resolveAll([paper, childTheme, lost, first, second, invalidTheme], { focusRing: 3, measure: 40 });
    const results = Record.fromEntries([...themes].map(([id, theme]) => [id, Result.match(theme, { onSuccess: ({ focusRing, measure, radius: { control, popup } }) => ({ focusRing, measure, control, popup }), onFailure: ({ reason }) => reason._tag })]));

    assert.deepStrictEqual(results, { paper: { focusRing: 3, measure: 60, control: 0.25, popup: 0.25 }, childTheme: { focusRing: 3, measure: 60, control: 0.25, popup: 1 }, lost: 'Missing', first: 'Circular', second: 'Circular', invalidTheme: 'Unreadable' });
});

it('loses no theme: another under a taken id and one changed elsewhere become copies, and one it cannot read stays as it was', () => {
    const newer = { version: 2, panes: [] };
    const editedTheme = ThemeDocument.make({ ...paper, rules: { measure: 70 } });
    const elsewhere = ThemeDocument.make({ ...paper, rules: { measure: 50 } });
    const steps = [ThemeDocument.add(paper), ThemeDocument.replace(paper, elsewhere), ThemeDocument.replace(paper, editedTheme), ThemeDocument.add(paper)];
    const library = steps.reduce<typeof ThemeDocument.Library.Type>((themes, update) => update(themes), { newer });
    const { documents, unreadable } = ThemeDocument.read(library);

    assert.deepStrictEqual(
        documents.map(({ id, name, rules }) => [id, name, rules['measure']]),
        [
            ['paper', 'Paper', 50],
            ['paper-2', 'Paper 2', 70],
            ['paper-3', 'Paper 3', 60],
        ],
    );
    assert.deepStrictEqual([library['newer'], Record.keys(unreadable)], [newer, ['newer']]);
});

it('hands a theme on as a file and as a link, and refuses a text that is none', () => {
    assert.deepStrictEqual([ThemeDocument.parse(childTheme.toText()), ThemeDocument.fromLink(childTheme.toLink())], [Result.succeed(childTheme), Result.succeed(childTheme)]);
    assert.match(childTheme.toLink(), /^[\w\-]+$/v);
    assert.deepStrictEqual(
        [ThemeDocument.parse('{"id":"x"}'), ThemeDocument.fromLink('%')].map((result) => Result.match(result, { onSuccess: () => 'read', onFailure: ({ reason }) => reason._tag })),
        ['Unreadable', 'Unreadable'],
    );
});
