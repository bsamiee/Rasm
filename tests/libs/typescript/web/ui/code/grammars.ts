import { CodeBlock } from '@rasm/web-ui/code/block';
import { CodeHighlighter } from '@rasm/web-ui/code/highlighter';
import { Layer } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const typescript = () => import('@shikijs/langs/typescript');

const grammars = { css: () => import('@shikijs/langs/css'), markdown: () => import('@shikijs/langs/markdown'), ts: typescript, typescript };

const revisions = ['const a = 1;', 'const a = 1;\nconst text = `b ${a}`;\n', 'const a = 1;\n/* const text = `b ${a}`;\n\nlet c = [a];', 'const a = 1;\n/* const text = `b ${a}`; */\n\nlet c = [a];', 'const a = 1;\n\nlet c = [a];\r\nlet d;', '', 'const a = 1;\n\nlet c = [a];\nlet d;'];

const codeLayer = Layer.mergeAll(CodeBlock.HighlightCode.layer, CodeBlock.CopyText.layer).pipe(Layer.provideMerge(CodeHighlighter.layer({ grammars })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { codeLayer, grammars, revisions };
