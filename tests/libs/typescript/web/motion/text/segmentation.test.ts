import { assert, it } from '@effect/vitest';
import { TextSegmentation } from '@rasm/web-motion/text/segmentation';
import { Array, Iterable, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Texts = Schema.String.check(Schema.isMaxLength(24));

// --- [FIXTURES] ------------------------------------------------------------------------

const match = (from: string, to: string, options: Parameters<TextSegmentation['match']>[1] & { readonly locale?: string } = {}) => TextSegmentation.of(from, options.locale).match(TextSegmentation.of(to, options.locale), options);

const kept = (from: string, to: string, options: Parameters<typeof match>[2] = {}) => {
    const { after } = match(from, to, options);
    const drawn = after.map((unit) => ({ ...unit, shown: Option.isSome(unit.from) ? unit.text : '·'.repeat(Iterable.size(new Intl.Segmenter().segment(unit.text))) }));
    const [end, parts] = Array.mapAccum(drawn, 0, (at, { start, text, shown }) => [start + text.length, `${to.slice(at, start)}${shown}`]);
    return parts.join('') + to.slice(end);
};

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { rule: 'a word that stays while others come and go', from: 'Transaction Safe', to: 'Processing Transaction', keeps: '·········· Transaction' },
    { rule: 'both words that trade places', from: 'hello world', to: 'world hello', keeps: 'world hello' },
    { rule: 'lines that trade places', from: 'alpha bravo\ncharlie delta', to: 'charlie delta\nalpha bravo', keeps: 'charlie delta\nalpha bravo' },
    { rule: 'no letter of an unrelated word', from: 'cat and dog', to: 'fish and bird', keeps: '···· and ····' },
    { rule: 'no letters of a word that ends alike', from: 'Order placed', to: 'Order delivered', keeps: 'Order ·········' },
    { rule: 'no letter across a word that stays', from: 'Copy Address', to: 'Address Copied', keeps: 'Address ······' },
    { rule: 'one of a word that comes twice', from: 'hello world', to: 'hello there hello', keeps: 'hello ····· ·····' },
    { rule: 'letters of a word that changes inside', from: 'Connecting', to: 'Connected', keeps: 'Connect··' },
    { rule: 'letters of a word that shrinks from the third to the first', from: 'Holding to Delete', to: 'Deleting', keeps: 'Delet···' },
    { rule: 'letters beside a changed mark', from: 'Hello, world!', to: 'Hello world', keeps: 'Hello world' },
    { rule: 'half of a name', from: 'getUserName', to: 'getUserEmail', keeps: 'getUser·····' },
    { rule: 'a path around its file', from: 'src/lib/morph.ts', to: 'src/lib/plugin.ts', keeps: 'src/lib/······.ts' },
    { rule: 'joined emoji whole', from: 'Hello 👨‍👩‍👧‍👦', to: 'Goodbye 👨‍👩‍👧‍👦', keeps: '······· 👨‍👩‍👧‍👦' },
    { rule: 'letters of a script written without spaces', from: 'こんにちは', to: 'こんばんは', locale: 'ja', keeps: 'こん··は' },
    { rule: 'words whose letters join', from: 'کتابخانه‌ی ملی', to: 'کتابخانه‌ی مرکزی', locale: 'fa', keeps: 'کتابخانه‌ی ·····' },
    { rule: 'letters that join, but for the one whose shape the change turns', from: 'کتاب خوب', to: 'کتابی خوب', locale: 'fa', keeps: 'کتا·· خوب' },
    { rule: 'whole words where told', from: 'Copy link', to: 'Copied link', unit: 'word', keeps: '······ link' },
] as const)('keeps $rule', ({ from, to, keeps, rule: _, ...options }) => {
    assert.strictEqual(kept(from, to, options), keeps);
});

it.each([
    { rule: 'forward past nine', from: '1,299', to: '1,301', steps: [0, 0, 1, 1, 2] },
    { rule: 'back past zero', from: '1,301', to: '1,299', steps: [0, 0, -1, -1, -2] },
    { rule: 'a new place up from zero', from: '999', to: '1,000', steps: [1, 0, 1, 1, 1] },
    { rule: 'by its size below zero', from: '-5', to: '-4', steps: [0, -1] },
    { rule: 'places of a fraction by the point', from: '1.5', to: '1.25', steps: [0, 0, -3, -5] },
    { rule: 'by the decimal mark of the language', from: '1.234,5', to: '1.235,5', locale: 'de', steps: [0, 0, 0, 0, 1, 0, 0] },
    { rule: 'digits of other scripts', from: '۱٬۲۹۹', to: '۱٬۳۰۱', locale: 'fa', steps: [0, 0, 1, 1, 2] },
    { rule: 'a clock through its sixty', from: '12:59', to: '13:00', steps: [0, 1, 0, 1, 1] },
    { rule: 'a countdown through its sixty', from: '10:00', to: '09:59', steps: [-1, -1, 0, -1, -1] },
    { rule: 'up alone where told', from: '21', to: '19', trend: 'up', steps: [9, 8] },
    { rule: 'the shorter way where told', from: '18', to: '21', trend: 'nearest', steps: [1, 3] },
    { rule: 'once around below a place that moved', from: '120', to: '140', turns: 1, steps: [0, 2, 10] },
    { rule: 'on their own on each side of a space', from: '3 of 10', to: '4 of 9', steps: [1, 0, -1] },
] as const)('turns $rule', ({ from, to, steps, rule: _, ...options }) => {
    assert.deepStrictEqual(
        match(from, to, options).after.map((unit) => unit.steps),
        [...steps],
    );
});

it.prop('accounts for each piece of both texts once, whatever they hold', { from: Texts, to: Texts }, ({ from, to }) => {
    const { after, left } = match(from, to);
    const sources = after.flatMap((unit) => Option.toArray(unit.from));
    const inked = (text: string) => text.replaceAll(/\s/gv, '');
    const read = (spans: readonly { readonly start: number; readonly text: string }[]) =>
        spans
            .toSorted((first, second) => first.start - second.start)
            .map(({ text }) => text)
            .join('');

    assert.strictEqual(inked(read(after)), inked(to));
    assert.strictEqual(inked(read([...sources, ...left])), inked(from));
});
