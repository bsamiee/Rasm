import { Array, Cause, Data, Effect, Iterable, Option, Predicate } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class CMakeLists extends Data.Class<{ readonly text: string; readonly file: string }> {
    static readonly filename = 'CMakeLists.txt';

    get #tokens() {
        const match = /(?<bracket>#?\[(?<equals>=*)\[)|(?<trivia>#[^\n\r]*|[\t\n\r ]+)|(?<quoted>"(?:\\[\s\S]|[^"\\])*")|(?<paren>[\(\)])|(?<bare>(?:\\[\s\S]|[^\t\n\r "#\(\)\\])+)/vy;
        const spans = Iterable.unfold(Number(this.text.startsWith('\uFEFF')), (at) => {
            match.lastIndex = at;
            const token = match.exec(this.text);
            const { bracket, equals, trivia, quoted, paren, bare } = token?.groups ?? {};
            const end = match.lastIndex;
            const closing = bracket === undefined ? '' : `]${equals ?? ''}]`;
            const close = closing === '' ? end : this.text.indexOf(closing, end);
            const first = bracket === undefined ? at : end + (/^\r?\n/v.exec(this.text.slice(end, end + 2))?.[0].length ?? 0);
            const start = first + Number(quoted !== undefined);
            const stop = close - Number(quoted !== undefined);
            return token === null || close < 0 ? Option.none() : Option.some([trivia !== undefined || bracket?.startsWith('#') === true ? undefined : { bare: bare !== undefined, paren, start, end: stop }, close + closing.length]);
        });
        return Array.mapAccum(Iterable.filter(spans, Predicate.isNotUndefined), 0, (level, { bare, paren, start, end }) => {
            const depth = level + Number(paren === '(') - Number(paren === ')');
            return [depth, { depth, name: bare && depth === 0 ? this.text.slice(start, end).toLowerCase() : undefined, opens: paren === '(', start, end }] as const;
        })[1];
    }

    calls(...names: readonly string[]): boolean {
        return this.#tokens.some((token, at, tokens) => token.name !== undefined && names.includes(token.name) && tokens[at + 1]?.opens === true);
    }

    get project() {
        const tokens = this.#tokens;
        const command = tokens.findIndex((token, at) => token.name === 'project' && tokens[at + 1]?.opens === true);
        const closes = tokens.findIndex(({ depth }, at) => at > command + 1 && depth === 0);
        return command === -1 || closes === -1 ? [] : tokens.slice(command + 2, closes).map(({ start, end }) => ({ start, end, value: this.text.slice(start, end) }));
    }

    get version() {
        const [, version] = Array.dropWhile(this.project, ({ value }) => value !== 'VERSION');
        return Effect.mapError(Effect.fromNullishOr(version), (cause) => new Cause.UnknownError(cause, `${this.file}: no VERSION in a project() call`));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeLists };
