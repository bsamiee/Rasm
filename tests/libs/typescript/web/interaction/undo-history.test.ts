import { assert, it } from '@effect/vitest';
import { UndoHistory } from '@rasm/web-interaction/undo-history';
import { Array, HashSet, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const typed = (words: readonly (readonly [present: string, options?: Parameters<typeof UndoHistory.commit>[2]])[]) => Array.reduce(words, UndoHistory.start(''), (history, [present, options]) => UndoHistory.commit(history, present, options));

const walk = (history: UndoHistory<string>, step: typeof UndoHistory.undo): readonly string[] => {
    const next = step(history);
    return next === history ? [] : [next.present, ...walk(next, step)];
};

const stepAt = (kind: string, time: number, canJoin = true) => ({ step: { kind, time }, canJoin });

// --- [TESTS] ---------------------------------------------------------------------------

it('takes back a run of one kind at once, and stops where the kind, a pause or the caller ended it', () => {
    const history = typed([
        ['p', stepAt('insert', 0)],
        ['pl', stepAt('insert', 400)],
        ['pla', stepAt('insert', 800)],
        ['plan', stepAt('insert', 1300)],
        ['pla', stepAt('delete', 1400)],
        ['plan B', stepAt('insert', 1500)],
        ['plan B2', stepAt('insert', 1600, false)],
        ['plan', undefined],
    ]);
    assert.deepStrictEqual(walk(history, UndoHistory.undo), ['plan B2', 'plan B', 'pla', 'plan', 'pla', '']);
});

it('goes forward through what it took back until something new is written', () => {
    const history = typed([['plan'], ['section'], ['detail']]);
    const back = UndoHistory.undo(UndoHistory.undo(history));
    assert.deepStrictEqual(walk(back, UndoHistory.redo), ['section', 'detail']);
    assert.deepStrictEqual(walk(UndoHistory.commit(back, 'roof'), UndoHistory.redo), []);
    assert.deepStrictEqual(walk(UndoHistory.commit(back, 'roof'), UndoHistory.undo), ['plan', '']);
});

it('drops the oldest step past its depth', () => {
    assert.deepStrictEqual(
        walk(
            typed([
                ['plan', { depth: 2 }],
                ['section', { depth: 2 }],
                ['detail', { depth: 2 }],
            ]),
            UndoHistory.undo,
        ),
        ['section', 'plan'],
    );
});

it('changes what is present without a step, and lets nothing join it', () => {
    const typing = UndoHistory.commit(UndoHistory.start('p'), 'pl', stepAt('insert', 0));
    const replaced = UndoHistory.replace(typing, 'plan');
    assert.deepStrictEqual(walk(replaced, UndoHistory.undo), ['p']);
    assert.deepStrictEqual(walk(UndoHistory.commit(replaced, 'plans', stepAt('insert', 10)), UndoHistory.undo), ['plan', 'p']);
});

it('lets the caller keep what came since when it goes back', () => {
    const opened = UndoHistory.commit(UndoHistory.start(['plan']), ['plan', 'section']);
    const kept = UndoHistory.undo(opened, (held, present) => [...held, ...present.filter((tab) => !held.includes(tab))]);
    assert.deepStrictEqual(kept.present, ['plan', 'section']);
    assert.deepStrictEqual(UndoHistory.undo(kept), kept);
});

it('saves its steps with the value of a model', () => {
    const Saved = Schema.fromJsonString(Schema.toCodecJson(UndoHistory.of(Schema.HashSet(Schema.String))));
    const history = UndoHistory.commit(UndoHistory.start(HashSet.make('plan')), HashSet.make('plan', 'section'), stepAt('pick', 5));
    assert.deepStrictEqual(Schema.decodeSync(Saved)(Schema.encodeSync(Saved)(history)), history);
});
