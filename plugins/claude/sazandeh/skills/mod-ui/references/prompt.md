# [AROUND_THE_PROMPT]

Rows and cells around the prompt draw from `render` rows over the one state value, and `Ui.draft` reads and paints the composer. Template `templates/above-prompt.ts` holds a band row with `+N` overflow into a pane and a `PromptHint` tail.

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

`Engine.Delivery.Band` and a render `AbovePrompt` row draw one site, and the render row sits outermost, so its `next()` is the band rows `Engine.Delivery.Band` delivered:
- `Engine.Delivery.Band({ group, rows })` holds label rows keyed by press key, `band.press(key)` answers a press, and `rows: {}` clears a group
- `band.press` failures log `message="element handler failed"` with `element`, `component`, `requestId`, and `surface`
- `Engine.Delivery.Band` raises an OS notification per new row key and retracts it when the row goes, so it suits asks the person returns to
- Standing rows of state are render rows
- Render rows draw any element, read the state value, and raise no notification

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

## [05]-[COMPOSER]

`Ui.draft` reads and writes the composer and never submits it, as a model turn goes through `Engine.deliver(Engine.Delivery.Message)`:
- `read` answers the composer's `text` and `cursor`
- `fill({ text, mode, cursor })` places text with `replace`, `append`, or `insert`
- Refused fills answer `isFilled: false` with a `refusal` (`dialog`, `no_composer`, `unanswered`)
- `paint(runs)` styles ranges of the current text without changing text or caret, and paints again when the text changed between read and paint
- `suggest({ text })` shows a dim suggestion in an empty composer that Tab or the right arrow takes, and the engine stamps `origin`
- `suggest` answers `isShown: false` while the composer holds text or a turn runs
- Hooks `prompt.fill`, `prompt.paint`, `prompt.suggest` rewrite or drop another plugin's composer calls, `{ isShown: false }` dropping a suggestion
- `ui.offer` fires with `{ kind: 'suggestion', place: 'prompt' }` before the engine generates its own suggestion: `{ isShown: false }` declines it and saves the model request, asked anew each time
- A `ui.offer` hook with no `match` hears toasts and suggestions alike: `hooks: { 'ui.offer': { match: { place: 'toast' }, run } }` hears toasts alone
