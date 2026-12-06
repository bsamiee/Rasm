import { Array, Cause, Effect } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILENAME = 'CMakeLists.txt';
const TOKEN = /#\[(?<comment>=*)\[[\s\S]*?\]\k<comment>\]|#[^\n]*|\[(?<bracket>=*)\[[\s\S]*?\]\k<bracket>\]|"(?<quoted>(?:\\[\s\S]|[^"\\])*)"|[^\s()#"]+|[()]/dgu;

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseProject = (text: string) => {
    const [, tokens] = Array.mapAccum(
        text.matchAll(TOKEN).filter(([token]) => !token.startsWith('#')),
        0,
        (outer, { 0: token, index, indices }) => {
            const depth = outer + Number(token === '(') - Number(token === ')');
            const [start, end] = indices?.groups?.['quoted'] ?? [index, index + token.length];
            return [depth, { depth, start, end, value: text.slice(start, end) }] as const;
        },
    );
    const called = Array.dropWhile(tokens, ({ depth, value }) => depth > 0 || value.toLowerCase() !== 'project');
    return Array.takeWhile(called.slice(2), ({ depth }) => depth > 0);
};

const findVersion = (text: string, at: string) => {
    const [, version] = Array.dropWhile(parseProject(text), ({ value }) => value !== 'VERSION');
    return Effect.mapError(Effect.fromNullishOr(version), (cause) => new Cause.UnknownError(cause, `${at}: no VERSION in a project() call`));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const cmakeLists = Object.assign(parseProject, { filename: FILENAME, findVersion });

// --- [EXPORTS] -------------------------------------------------------------------------

export { cmakeLists };
