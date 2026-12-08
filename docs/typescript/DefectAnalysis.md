# [DEFECT_ANALYSIS]

`libs/typescript/system/tui/components/dialog.ts` is a drawing of a dialog, not a dialog. It hardcodes the presentation decisions a library has no right to make, and it leaves out the behavior a library exists to provide. The color scale's `[50 … 950]` steps fail the same way in data form: they store the result of a design process and throw away the process. AntiPatterns.md holds each family with its replacement form.

## [01]-[INSTANCE_OVER_CONCEPT]

A library exists so that many callers can reuse one concept. A concept has three parts:
- what varies between uses;
- what must always hold;
- what it does when the user acts.

Most defects found in the rebuilds come from writing one instance instead: one caller's choices frozen into code, the variation left to whoever copies it next, and the behavior left out because that one use didn't need it. Ask three questions of any module: what varies, what must hold, and what does the user do with it? If the answers are "nothing", "nothing" and "look at it", the module is an instance.

## [02]-[TUI_DIALOG]

The whole file is one expression: a full-screen absolute box at `zIndex: 1` filled with the scrim color, centering a bordered box with `padding: 1`, `gap: 1`, a width the caller passes in, a title and children.

### [02.1]-[NO_BEHAVIOR]

A dialog is an interaction contract, the APG modal dialog pattern:
- focus moves in on open, Tab cycles inside, and focus returns to the opener on close;
- Escape asks to close, and the owner can refuse, for example over an unsaved form;
- Enter runs the default action;
- the screen underneath gets no keys and no mouse input;
- nested dialogs stack, and only the top one is live;
- it produces a result: a boolean, an optional value or a choice.

The file holds none of that. It has no model, no open and closed lifecycle and no return value. It is a view helper, so nothing can `yield*` it. It isn't modal either: a colored scrim stops no input.

### [02.2]-[HARDCODED_PRESENTATION]

The file decides four things that belong elsewhere:
- Placement: "centered over the whole screen" is hardcoded. Sheets, anchored popovers, top-aligned palettes and bottom drawers are all overlays with other placements. Placement belongs to an overlay layer the dialog asks for.
- Stacking: `zIndex: 1` is a literal, and toast.ts uses the same `zIndex: 1`, so a toast and a dialog collide and two dialogs can't stack. Stacking order is a position in a layer stack, never a number.
- Spacing: `padding: 1` and `gap: 1` are cell counts, and the same literals repeat in toast, list, shell and keymap. No theme can change density. Spacing is a theme scale; components name a step.
- Size: the width is a raw `number | "N%"` handed to the caller, with no sizing policy. A terminal dialog sizes to its content within bounds taken from the terminal's columns and rows, reflows on resize, and wraps or truncates by grapheme width.

### [02.3]-[BROKEN_CONSISTENCY]

The file breaks the SDK's own consistency in three ways:
- Two ways to reach the theme: dialog.ts and form.ts take it as an argument, while toast.ts and progress.ts read it from context through `reads`. One dependency reached two ways means callers thread it by hand, and the two paths drift.
- Two kinds of component: components/ mixes `OpenTui.component` definitions with plain view functions, so nobody can say what a component is in the SDK.
- Its own parts go unused: Escape and Enter don't go through keymap.ts, and nothing shares a layer with the toasts. Every future overlay would copy this file and drift.

### [02.4]-[REPLACEMENT]

A real SDK provides these instead:
- One overlay layer host. It owns the stack, the scrim, input blocking, focus save and restore, and placement: center, an edge, or anchored to an element.
- Dialog primitives with behavior. `confirm`, `prompt` and `choose` return their result as an Effect, with keys from the keymap and a close request the owner can refuse.
- Presentation entirely from theme tokens, with size bounds taken from the terminal's dimensions.
- One component model, with the theme read from context.

## [03]-[COLOR_STEPS]

The old `Scale.tonal` mapped eleven numbers linearly onto OKLCH lightness between fixed bounds of 0.98 and 0.14, and held the seed's chroma at every step.

### [03.1]-[MEANINGLESS_NUMBERS]

The step numbers are Tailwind and Material naming labels, yet the code used them as quantities: lightness came from `(step − 50) / 900`. Renaming a label would change a color.

### [03.2]-[OUTCOME_WITHOUT_PROCESS]

Designers pick steps to meet requirements: text readable on this surface, a border visible on that one. The list freezes one result for one background and drops the requirements, which causes three problems:
- Nothing about "500" promises any contrast. Legibility depends on the surface a color sits on, and the scale never saw one.
- Every consumer has to know which step to use where. Each learns it differently, and accessibility failures surface late.
- Eleven steps exist whether a theme needs four or fifteen.

### [03.3]-[WRONG_COLOR_MODEL]

The math is wrong about color too:
- Equal lightness steps aren't equal contrast steps, because both WCAG and APCA are nonlinear in lightness.
- Each hue holds a different amount of chroma at each lightness. Holding the seed's chroma pushes the light and dark ends out of gamut, and gamut mapping then pulls them back, shifting hue and wasting vividness.
- Yellow and blue at "500" differ widely in how light they look.

### [03.4]-[REPLACEMENT]

The replacement landed in b1596bc264 and 6469fa3a50. `Scale.solve(seed, { backdrops, targets })` works the other way round:
- Requirements are the input: WCAG and APCA targets together, against every backdrop the tones sit on.
- Tones are the solved output, refined to the engine's precision.
- Chroma is the seed's share of the gamut boundary at each lightness and hue.
- The step count equals the number of targets.
- `at(level)` returns the tone that meets a requirement, or none when no tone can, so the scale never claims contrast it doesn't have.

The old file held 14 literal constants. The new one states only the lightness ends 0 and 1, a 0.5 midpoint and a default hue shift of 0.

## [04]-[FAMILIES]

The recurring problem families the rebuilds found:

| [INDEX] | [FAMILY]                             | [EXAMPLES]                                                                                                                                       | [WHY_IT_FAILS]                                              | [REPLACEMENT]                                                                      |
| :-----: | :----------------------------------- | :----------------------------------------------------------------------------------------------------------------------------------------------- | :---------------------------------------------------------- | :--------------------------------------------------------------------------------- |
|  [01]   | Literal snapshots of a rule          | Scale steps; a 36-step lightness ladder; a terminal role table mapping every role to `'panel'`; ANSI ranges by hand; 60 rem values, 5 z-indexes, 5 breakpoints in one site's CSS; `120ms ease-out`; separate geometry tolerances | Freezes one decision without its reason; can't adapt; drifts | The rule and its inputs, then derive: contrast solving, the xterm formula, a fluid type scale, tolerance relations, theme scales |
|  [02]   | Presentation hardcoded in libraries  | The dialog's placement, z-index and spacing; a toast at `right: 1, bottom: 1`; widths as raw props                                                | Takes taste decisions callers can't change; overlays collide | Theme tokens, layer and placement services, size bounds from the viewport           |
|  [03]   | Visual shells without behavior       | The dialog; an image viewer advertising arrow keys with no handler; an SSE client ending on a dropped connection                                  | Looks finished, fails on first interaction                  | Behavior first (APG contracts, typed results, reconnect semantics), proven with runs |
|  [04]   | Strings deciding behavior            | Raw `Sec-Fetch-Site` compares; 57 color-space name strings; four MIME regex copies; `members[3]`; `'rgba' \| 'argb'`; string-joined cache keys     | Typos compile, cases aren't exhaustive, logic scatters      | Typed values or tagged unions decoded once; keyed tables; exhaustive matches        |
|  [05]   | Illegal states representable         | `canSign` beside `sign`; an upload as 7 loose fields plus a module Map; deduplication answering an in-flight duplicate with success, losing events; getters returning fresh values, breaking equality | Invalid combinations reach runtime; races lose data         | Unions over valid states; schema construction; methods instead of fresh-value getters |
|  [06]   | Hand-rolled platform members         | MIME parsing in 4 copies; problem titles in 5; Retry-After; retrying every 4xx; an IP network parser; JSON through `fromJsonString(Unknown)`; queue and dedup loops copying `PersistedQueue`; redirect policy in 4 copies | Weaker than the real member; each copy carries its own defects | The declaration read, the member called directly                                   |
|  [07]   | Wrong boundaries and coupling        | Hosting giving every app auth; media depending on pdf; metadata stripping in product code; `node:` imports in isomorphic packages breaking UXP and browser bundles; a library choosing the platform HTTP layer; a theme passed by argument | Packages can't be used apart; one change breaks another     | Layers composed only where declared; one field per package; `.node.ts` boundaries; services from context |
|  [08]   | Capability removed for no reader     | Upload resume, progress and abort; tracing dropped with mount options; gamut projections and spline gradients                                     | Capability disappears silently                              | The capability rebuilt in the new shape                                             |
|  [09]   | Structure and naming                 | One-file folders; coined names (`wire`, `patterns`, `paper`, `contracts`); grab-bag packages; `Object.assign(probe, {...})` bundling unrelated tools onto a function | Concepts can't be found; names hide what code is            | Field terms; folders for categories of two or more files; one concept per package; statics only for a concept's own operations |
|  [10]   | Process failures                     | Half-applied refactors breaking the Nx graph for every agent; report claims taken as proof; cosmetic swaps made to satisfy a checker; tests bent to a wrong rule | Blocks everyone; hides defects; quality only looks higher   | A module and all its importers changed in one step; proof by runs; wrong checkers rebuilt |

## [05]-[APPLICATION]

How the analysis applies to further work:
- Terminal and web component SDKs provide one overlay layer host, behavioral primitives on it, presentation from theme tokens, and one component model reading services from context.
- Components name a token step and never write a number.
- Reviews treat every family in `[04]` as a finding.
