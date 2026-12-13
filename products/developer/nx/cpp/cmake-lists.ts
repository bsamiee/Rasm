import { Array, Cause, Data, Effect } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOKEN = /#\[(?<comment>=*)\[[\s\S]*?\]\k<comment>\]|#[^\n]*|\[(?<bracket>=*)\[[\s\S]*?\]\k<bracket>\]|"(?<quoted>(?:\\[\s\S]|[^"\\])*)"|[^\s()#"]+|[()]/dgu;

// --- [MODELS] --------------------------------------------------------------------------

class CMakeLists extends Data.Class<{ readonly text: string; readonly file: string }> {
    static readonly filename = 'CMakeLists.txt';

    private get tokens() {
        const [, tokens] = Array.mapAccum(
            this.text.matchAll(TOKEN).filter(([token]) => !token.startsWith('#')),
            0,
            (outer, { 0: token, index, indices }) => {
                const depth = outer + Number(token === '(') - Number(token === ')');
                const [start, end] = indices?.groups?.['quoted'] ?? [index, index + token.length];
                return [depth, { depth, start, end, value: this.text.slice(start, end) }] as const;
            },
        );
        return tokens;
    }

    get registersTests() {
        return this.tokens.some(({ depth, value }) => depth === 0 && (value === 'add_test' || value === 'include'));
    }

    get project() {
        return Array.takeWhile(Array.dropWhile(this.tokens, ({ depth, value }) => depth > 0 || value.toLowerCase() !== 'project').slice(2), ({ depth }) => depth > 0);
    }

    get version() {
        const [, version] = Array.dropWhile(this.project, ({ value }) => value !== 'VERSION');
        return Effect.mapError(Effect.fromNullishOr(version), (cause) => new Cause.UnknownError(cause, `${this.file}: no VERSION in a project() call`));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeLists };
