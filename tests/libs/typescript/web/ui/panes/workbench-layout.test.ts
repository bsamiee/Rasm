import { assert, describe, it } from '@effect/vitest';
import { UndoHistory } from '@rasm/web-interaction/undo-history';
import { WorkbenchLayout } from '@rasm/web-ui/panes/workbench-layout';
import { Array, Record, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Step = Schema.TaggedUnion({ Open: { path: Schema.Literals(['a', 'b', 'c', 'd']), kind: Schema.Literals(['regular', 'preview']) }, Close: { index: Schema.Literals([0, 1, 2]) }, Split: { index: Schema.Literals([0, 1, 2]), side: Schema.Literals(['start', 'end', 'top', 'bottom']) }, Reopen: {}, Back: {}, Undo: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const initialLayout = ['plan', 'section', 'detail'].reduce((layout, path) => layout.open(path), WorkbenchLayout.fromSizes({ files: 1, editor: 3 }, ['files']));

const getTabIds = ({ groups }: WorkbenchLayout) => Record.map(groups, ({ tabs }) => tabs.map(Struct.get('id')));

const run = (history: UndoHistory<WorkbenchLayout>, step: typeof Step.Type): UndoHistory<WorkbenchLayout> => {
    const { present } = history;
    const tabAt = (index: number) => present.tabs[index]?.id ?? '';
    return Step.match(step, {
        Open: ({ path, kind }) => UndoHistory.replace(history, present.open(path, { kind })),
        Close: ({ index }) => UndoHistory.replace(history, present.closeTab(tabAt(index))),
        Split: ({ index, side }) => UndoHistory.commit(history, present.moveTab(tabAt(index), { referencePane: present.owner(tabAt(index)) ?? '', side })),
        Reopen: () => UndoHistory.replace(history, present.reopenTab()),
        Back: () => UndoHistory.replace(history, present.navigate(-1)),
        Undo: () => UndoHistory.undo(history, WorkbenchLayout.restore),
    });
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('WorkbenchLayout', () => {
    it.prop('keeps each tab once in a pane that stands, shows a pane it holds, and is saved whole, whatever a person did', { steps: Schema.Array(Step).check(Schema.isMaxLength(25)) }, ({ steps }) => {
        const { present } = Array.reduce(steps, UndoHistory.start(WorkbenchLayout.fromSizes({ files: 1, editor: 3 }, ['files'])), run);
        const { tree, groups, active, tabs } = present;
        const ids = tabs.map(Struct.get('id'));
        assert.strictEqual(new Set(ids).size, ids.length);
        assert.sameMembers([...tree.panes], ['files', ...Struct.keys(groups)]);
        assert.include(tree.visible, active);
        assert.isTrue(Struct.keys(groups).every((pane) => present.selected(pane) !== undefined || ids.length === 0));
        const Saved = Schema.fromJsonString(WorkbenchLayout);
        assert.deepStrictEqual(Schema.decodeSync(Saved)(Schema.encodeSync(Saved)(present)), present);
    });

    it('closes a pane with its last tab, and brings the tab back where it stood', () => {
        const split = initialLayout.moveTab('section', { referencePane: 'editor', side: 'end' });
        assert.deepStrictEqual(getTabIds(split), { editor: ['plan', 'detail'], 'editor 2': ['section'] });
        assert.deepStrictEqual(getTabIds(split.closeTab('section')), { editor: ['plan', 'detail'] });
        assert.deepStrictEqual(getTabIds(initialLayout.closeTab('section').reopenTab()), { editor: ['plan', 'section', 'detail'] });
        assert.strictEqual(initialLayout.closeTab('section').reopenTab().selected()?.id, 'section');
    });

    it('gives back the panes on undo and leaves a tab closed or opened since as it is', () => {
        const history = UndoHistory.commit(UndoHistory.start(initialLayout), initialLayout.moveTab('section', { referencePane: 'editor', side: 'end' }));
        const later = UndoHistory.replace(history, history.present.closeTab('plan').open('roof', { pane: 'editor 2' }));
        const back = UndoHistory.undo(later, WorkbenchLayout.restore);
        assert.deepStrictEqual(getTabIds(back.present), { editor: ['section', 'detail', 'roof'] });
        assert.deepStrictEqual(getTabIds(UndoHistory.redo(back, WorkbenchLayout.restore).present), { editor: ['detail'], 'editor 2': ['section', 'roof'] });
    });

    it('puts a tab back on undo into the pane and the order it was moved from, beside one opened since', () => {
        const split = initialLayout.moveTab('detail', { referencePane: 'editor', side: 'end' });
        const undoMove = (from: WorkbenchLayout, to: Parameters<WorkbenchLayout['moveTab']>[1]) => {
            const history = UndoHistory.commit(UndoHistory.start(from), from.moveTab('section', to));
            return getTabIds(UndoHistory.undo(UndoHistory.replace(history, history.present.open('roof', { pane: 'editor' })), WorkbenchLayout.restore).present);
        };
        assert.deepStrictEqual(undoMove(split, { pane: 'editor 2' }), { editor: ['plan', 'roof', 'section'], 'editor 2': ['detail'] });
        assert.deepStrictEqual(undoMove(initialLayout, { pane: 'editor', before: 'plan' }), { editor: ['plan', 'section', 'detail', 'roof'] });
        assert.deepStrictEqual(undoMove(initialLayout, { pane: 'editor', before: 'detail' }), { editor: ['plan', 'section', 'detail', 'roof'] });
    });

    it('shows a file where it stands, and opens it a second time beside it when asked', () => {
        assert.deepStrictEqual(getTabIds(initialLayout.open('plan')), getTabIds(initialLayout));
        const twice = initialLayout.open('plan', { side: 'end' });
        assert.deepStrictEqual(getTabIds(twice), { editor: ['plan', 'section', 'detail'], 'editor 2': ['plan 2'] });
        assert.strictEqual(twice.selected()?.document, 'plan');
    });

    it('replaces a preview by the next one, and keeps it once it is marked', () => {
        const preview = initialLayout.open('roof', { kind: 'preview' });
        assert.deepStrictEqual(getTabIds(preview.open('stair', { kind: 'preview' })), { editor: ['plan', 'section', 'detail', 'stair'] });
        assert.deepStrictEqual(getTabIds(preview.setTabKind('roof', 'regular').open('stair', { kind: 'preview' })), { editor: ['plan', 'section', 'detail', 'roof', 'stair'] });
        assert.deepStrictEqual(getTabIds(preview.setTabKind('roof', 'pinned').closeTab('roof')), { editor: ['plan', 'section', 'detail', 'roof'] });
    });
});
