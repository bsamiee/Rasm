# [AROUND_THE_PROMPT]

Rows and cells around the prompt draw from `render` rows over the one state value, and `Engine.prompt` reads and fills the composer. Template `templates/above-prompt.ts` holds a band row with `+N` overflow into a pane and a `PromptHint` tail.

## [01]-[BAND]

`AbovePrompt` is the band above the composer, one row per plugin, raised on every attached surface:
- `e.props.hasSurvey` true -> answer `next()`, as a survey holds the band
- Nothing to show -> answer `next()`, so other plugins' rows and the engine's `[-]` mark stand
- `e.props.isCollapsed` true -> the tree still returns and nothing of it shows; the person collapses the band with `ctrl+x ctrl+a`
- `e.props.maxRows` bounds the rows that show whole, and a taller tree scrolls in an engine window of `scroll.bodyRows`
- Fullscreen bands take at most half the terminal, the prompt included
- `e.props.bodyColumns` is the band's width less the engine's five columns for `[-]`, the width to cut labels to
- `ctrl+x tab` moves the keys into the band, Enter presses the ringed Button, and the band keeps the ring across a redraw by `key`
- Band Buttons take no `hotkey`, so a press is a click or Enter after `ctrl+x tab`
- Overflow past the Buttons the row holds becomes one `+N` Button opening a pane of the whole list, and a row press opens that pane scrolled to it

`Ui.band` holds rows of labels any hook sets, for a mod with no drawing of its own:

```ts
const ask = (id: string) => Ui.use(({ band }) => band('approvals', { [id]: { label: `approve ${id}`, onPress: approve(id) } }));
```

- `band(group, rows)` replaces a group whole, `{}` clears it, and every group draws as Buttons with nothing else declared, yielding to a survey
- An `AbovePrompt` row of the mod draws around them, as its `next()` answers those Buttons
- Each new row key raises an OS notification and takes it back when the row goes, so it suits asks the person returns to
- `onPress` keeps the services of the hook that set the row, and its failure logs `message="element handler failed"`
- Standing rows of state are render rows, which draw any element and raise no notification

## [02]-[STACK]

`AbovePromptList` and `BesidePromptList` order what each plugin drew:
- `AbovePromptList` holds `rows`, one per plugin that drew a band row
- Rewrites hide or reorder rows by `next({ rows })` with rows they were handed, never copies
- `next({ rows: [] })` hides every row while a wrapper of the mod draws around the stack
- `BesidePromptList` holds `plugins`, the cells drawn this frame left to right, raised in fullscreen alone

## [03]-[CELL]

`BesidePrompt` is the room right of the prompt, raised on terminal fullscreen and the desktop Code tab alone:
- `e.props.maxColumns` can be 0, and the cell is gone while the engine asks anything
- Cells hold `Box`, `Text`, and `Client` alone, take no keys and no `hover`, and keep a steady width, as the footer gives columns up to them
- Facts a cell shows also need an `AbovePrompt` row where no cell is raised:
  - `vscode`, `mobile`, and the main screen (`e.viewport?.isFullscreen !== true`)

## [04]-[FOOTER]

`PromptHint`, `SessionMode`, `StatusLine`, and `Spinner` take rewrites of their props:
- `PromptHint`:
  - `next({ tail })` adds a dim tail after ` · `
  - `next({ hint })` replaces the hint while `e.props.isDraft`
  - Own trees keep the permission mode before them
- `SessionMode`: `next({ modes: [...e.props.modes, label] })` adds a dim label:
  - Fullscreen draws it at the footer's right
  - Main layout draws it on its own row under the footer
- `StatusLine`: rows under the prompt from the `statusLine` setting; a mod writes no status line and no `$.ui.status`
- `Spinner`: `next({ word, message, suffix })` names a wait the mod causes, raised on terminal, desktop, and VS Code
- `Placeholder`: `next({ text })` replaces the dim example of an empty prompt, and an own tree fails

## [05]-[COMPOSER]

`Engine.prompt` reads and writes the composer, and a model turn goes through `Engine.session.send` or `Engine.prompt.submit`:
- `read` answers the composer's `text` and `cursor`
- `fill({ text, mode, cursor })` places text with `replace`, `append`, or `insert`
- Refused fills answer `isFilled: false` with a `refusal` (`dialog`, `no_composer`, `unanswered`)
- `Ui.paintDraft((box) => decorations)` styles ranges of the current text without changing text or caret
  - It paints again when the text changed between read and paint, 8 times unless `repaints` states a count
- `suggest({ text })` shows a dim suggestion in an empty composer that Tab or the right arrow takes, and the engine stamps `origin`
- `suggest` answers `isShown: false` while the composer holds text or a turn runs
- Hooks `prompt.fill`, `prompt.paint`, `prompt.suggest` rewrite or drop another plugin's composer calls, `{ isShown: false }` dropping a suggestion
- `ui.offer` fires with `{ kind: 'suggestion', place: 'prompt' }` before the engine generates a suggestion, asked anew each time
- `{ isShown: false }` on that offer declines the suggestion and saves its model request
- `ui.offer` hooks with no matcher hear toasts and suggestions alike, and `{ place: 'toast' }` hears toasts alone
