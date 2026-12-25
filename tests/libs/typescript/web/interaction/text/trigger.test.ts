import { assert, describe, it } from '@effect/vitest';
import { TextTrigger } from '@rasm/web-interaction/text/trigger';
import { Option } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const rules = [
    { sign: '@', maxWords: 2 },
    { sign: '/', position: 'start' },
    { sign: '#', position: 'line' },
    { sign: ':', characters: 'a-z0-9+', maxLength: 6 },
    { sign: '[[', position: 'anywhere' },
] as const;

const found = (written: string) => {
    const caret = written.indexOf('|');
    const text = written.replace('|', '');
    return TextTrigger.match(text, caret, rules).pipe(
        Option.map(({ sign, query, start, end }) => ({ sign, query, taken: text.slice(start, end) })),
        Option.getOrNull,
    );
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('match', () => {
    it.each([
        { written: '@|', sign: '@', query: '', taken: '@' },
        { written: 'Ask @ad|', sign: '@', query: 'ad', taken: '@ad' },
        { written: 'Ask (@ad|)', sign: '@', query: 'ad', taken: '@ad' },
        { written: 'Ask «@ad|', sign: '@', query: 'ad', taken: '@ad' },
        { written: '\uFFFC@ad|', sign: '@', query: 'ad', taken: '@ad' },
        { written: '@next wed|', sign: '@', query: 'next wed', taken: '@next wed' },
        { written: '@bo and @ad|', sign: '@', query: 'ad', taken: '@ad' },
        { written: '@jo|hn wrote', sign: '@', query: 'john', taken: '@john' },
        { written: '@|john', sign: '@', query: '', taken: '@' },
        { written: 'از @آدا|', sign: '@', query: 'آدا', taken: '@آدا' },
        { written: '＠ａｄ|', sign: '@', query: 'ad', taken: '＠ａｄ' },
        { written: '/cle|', sign: '/', query: 'cle', taken: '/cle' },
        { written: 'one\n#two|', sign: '#', query: 'two', taken: '#two' },
        { written: 'nice :+1|', sign: ':', query: '+1', taken: ':+1' },
        { written: 'see[[pl|', sign: '[[', query: 'pl', taken: '[[pl' },
    ])('reads $query of $sign in $written', ({ written, ...match }) => {
        assert.deepStrictEqual(found(written), match);
    });

    it.each(['ada@example|', 'Ask @ ad|', '@next wed the|', '@bo  ad|', ' /cle|', 'one #two|', 'at 10:30|', ':toolong|', '@ad\n|', 'ad|'])('finds none in %s', (written) => {
        assert.isNull(found(written));
    });
});
