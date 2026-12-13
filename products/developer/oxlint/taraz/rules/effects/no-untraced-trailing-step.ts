import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUILDS = { Layer: ['build', 'buildWithMemoMap', 'buildWithScope', 'forkMemoMap', 'launch'] };
const CONSUMES = { Stream: /^(?:run[A-Z]\w*|run|mk(?:String|ArrayBuffer|Uint8Array)|to(?:Pull|AsyncIterableEffect|ReadableStreamEffect|PubSub|PubSubTake|Queue))$/u };

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUntracedTrailingStep = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a trailing `Effect.fn` step returning no effect, which drops its span',
    messages: {
        untraced: '`{{step}}` returns a value outside `Effect`, so the span is dropped. Apply this step after the traced `Effect.fn` call.',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['fn'] }).flatMap((member) => {
                const named = Nodes.call(member);
                const step = Nodes.call(named)?.arguments.at(-1);
                const operation = Nodes.head(Scopes.origin(sourceCode, step));
                const namedSpan = typeof Scopes.value(sourceCode, named?.arguments[0])?.value === 'string';
                const returnsEffect = Members.is(sourceCode, operation, BUILDS) || Members.is(sourceCode, operation, CONSUMES);
                return step !== undefined && namedSpan && Members.is(sourceCode, operation, { Layer: /./u, Stream: /./u }) && !returnsEffect ? [{ node: step, messageId: 'untraced', data: { step: sourceCode.getText(step) } }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUntracedTrailingStep };
