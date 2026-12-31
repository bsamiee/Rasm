import { CodeBlock } from '@rasm/web-ui/code/block';
import { CodeHighlighter } from '@rasm/web-ui/code/highlighter';
import { Layer } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const typescript = () => import('@shikijs/langs/typescript');

// --- [COMPOSITION] ---------------------------------------------------------------------

const codeLayer = Layer.mergeAll(CodeBlock.HighlightCode.layer, CodeBlock.CopyText.layer).pipe(Layer.provideMerge(CodeHighlighter.layer({ grammars: { css: () => import('@shikijs/langs/css'), markdown: () => import('@shikijs/langs/markdown'), ts: typescript, typescript } })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { codeLayer };
