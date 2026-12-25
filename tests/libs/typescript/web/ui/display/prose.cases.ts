import { Prose } from '@rasm/web-ui/display/prose';
import { Schema } from 'effect';
import { Html, MarkdownParser } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const foundations = `# Foundations

Water sits at 2 m, see [the survey](/survey).

## Loads & *limits*

- [x] Pile test
- [ ] Settlement

## Loads & limits

| Pile | Load |
| :-- | --: |
| A1 | 1,200 kN |

#### بار مجاز

\`\`\`
const load = 1200;
\`\`\`
`;

const Report = Html.component({ name: 'Report', props: Schema.Struct({ text: Schema.String, idPrefix: Schema.optional(Schema.String) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.article.children(h.h1.children('Reports'), Prose(h, { document: MarkdownParser.parseMarkdownLenient(h.props.text).document, idPrefix: h.props.idPrefix })),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ProseCases = Case.make(Report, { page: { props: { text: foundations } }, answer: { props: { text: foundations, idPrefix: 'turn-3' } }, untitled: { props: { text: '## Step\n\n## Step\n\n## Step 2\n\n|  |  |\n| --- | --- |\n| A1 | 1,200 kN |' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProseCases };
