# [ANTI_PATTERNS]

Defect families the TypeScript rebuilds keep finding, each with its examples from this repository, the reason it fails, and the form that replaces it.

## [01]-[INSTANCE_OVER_CONCEPT]

Library code exists so that many callers can reuse one concept. A concept has degrees of freedom (what varies per use), invariants (what must always hold) and behavior (what it does in response to events).

Most defects below come from writing one instance instead:
- one caller's choices frozen into the code;
- the variation left to whoever copies it next;
- the behavior left out because the one instance didn't need it yet.

Ask of every module: what varies between uses, what must always hold, and what does the user do with it? If the answers are "nothing", "nothing" and "look at it", the module is an instance.

## [02]-[CASE_TUI_DIALOG]

The file is `libs/typescript/system/tui/components/dialog.ts`.

The whole file is one expression: a full-screen absolute box at zIndex 1 filled with the scrim color, centering a bordered box with `padding: 1`, `gap: 1`, a caller-given width, a title and children.

### [02.1]-[NO_BEHAVIOR]

- **The missing contract.** A dialog is an interaction contract, the APG modal dialog pattern:
  - focus moves into it on open, Tab and Shift+Tab cycle inside it, and focus returns to the element that opened it on close;
  - Escape asks to close, and the owner may refuse (an unsaved form);
  - Enter triggers the default action;
  - the screen beneath receives no keys and no mouse input while it is open;
  - nested dialogs stack, and only the top one is live;
  - it produces a result: confirm gives a boolean, prompt gives an optional value, choose gives a selection.

  None of that exists. What exists is styling. A caller gets a rectangle and has to build every one of those rules again, differently each time.
- **No state, no result.** It has no model, no open and closed lifecycle, no message type and no return value. In Effect UI terms it isn't an `OpenTui.component`. It's a view helper that takes `h` and returns boxes, so nothing in the program can await it (`yield* Dialog.confirm(...)`).
- **Not modal.** A scrim colored box doesn't stop input. Keys still reach the keymap and the focused element underneath, and mouse events still reach whatever sits under the scrim.

### [02.2]-[HARDCODED_PRESENTATION]

- **Placement:** `position: 'absolute', top: 0, left: 0, width: '100%', height: '100%', justifyContent: 'center', alignItems: 'center'` hardcodes "centered over the whole screen". Sheets, anchored popovers, top-aligned command palettes and bottom drawers are all overlays with other placements. Placement belongs to an overlay layer that the dialog asks for, not to the dialog.
- **Stacking:** `zIndex: 1` is a literal. toast.ts also uses `zIndex: 1`, so a toast and a dialog collide, and two dialogs can't stack. Stacking order is a fact of a layer stack: content, then modal overlays in open order, then toasts. The stack position yields the layer; a literal never does.
- **Spacing:** `padding: 1, gap: 1` are literal cell counts, and the same literals recur in toast.ts (`paddingX: 1`, `right: 1`, `bottom: 1`), list.ts, shell.ts and keymap.ts (`gap: 2`). A theme can't change density. Spacing is a theme scale; components name a step, never a number.
- **Size:** `width?: number | `${number}%`` hands raw layout to the caller and offers no sizing policy. A terminal dialog sizes to its content within bounds derived from the terminal's columns and rows. It reflows on resize, and wraps or truncates its title and body by grapheme width.

### [02.3]-[BROKEN_CONSISTENCY]

- **Two ways to read the theme.** dialog.ts and form.ts take `theme` as an argument, while toast.ts and progress.ts read `Theme.shared` through `reads`. One dependency reached two ways means callers thread it by hand through every layer, and the two paths drift. Components read the theme from context, and no component takes it as a parameter.
- **Mixed component models in one folder.** components/ holds real `OpenTui.component` definitions (Toaster, Progress) beside plain view functions (Dialog, Form). A reader can't tell what a "component" is in this SDK.
- **No use of its own parts.** It doesn't bind Escape or Enter through keymap.ts, doesn't register with any overlay or toast layering, and doesn't offer the actions its one reader (palette.ts) needs. Every future overlay would copy it and drift.

### [02.4]-[REPLACEMENT]

- **One overlay layer host.** It owns the stack, the scrim, input blocking for whatever lies beneath, and focus save and restore. It takes a placement (center, an edge, or anchored to an element) and hands out layers by stack position.
- **Behavioral dialog primitives built on that host.** `confirm`, `prompt`, `choose` and `custom` each return their result as an Effect. Escape and Enter bindings come from keymap.ts, with veto through a close request.
- **Presentation entirely from theme tokens.** Spacing steps, the elevation surface, the border role and the scrim role all come from the theme. Size bounds derive from the terminal's dimensions.
- **One component model.** Everything is a component reading the theme from context.

## [03]-[CASE_COLOR_STEPS]

The old `Scale.tonal` took the step list `[50, 100, 200, 300, 400, 500, 600, 700, 800, 900, 950]`.

It mapped them linearly onto OKLCH lightness between fixed bounds 0.98 and 0.14, and held the seed's chroma constant at every step.

### [03.1]-[MEANINGLESS_LABELS]

The step names come from Tailwind and Material naming conventions. They are labels, not quantities. The code still treated them as quantities: lightness came from `(step − 50) / (950 − 50)`. Renaming the labels would change the colors, so a naming convention was deciding color math.

### [03.2]-[OUTCOME_WITHOUT_PROCESS]

A designer picks steps to meet requirements: text readable on this background, a border visible on that surface, a hover state distinct from rest. The list keeps the frozen result of that process for one palette on one background and drops the requirements. So:
- **No guarantee.** Nothing about "500" promises any contrast. Whether a step is legible depends on the surface it sits on, and the scale never saw a surface.
- **The knowledge moves to every consumer.** Each caller has to know that text on canvas takes step 700 and text on panel takes 800. Each caller learns it separately and differently, so the results are inconsistent and accessibility failures surface late.
- **A fixed count.** Eleven steps exist whether a theme needs four tones or fifteen.

### [03.3]-[WRONG_COLOR_MODEL]

- **Lightness steps aren't contrast steps.** Equal OKLCH lightness steps don't give equal contrast steps under WCAG 2.1 or APCA, because both contrast models are nonlinear in lightness.
- **Constant chroma ignores the gamut.** Every hue has a different chroma capacity at each lightness: the gamut cusp sits at very different lightness for yellow and for blue. Holding the seed's chroma pushes light and dark steps out of gamut. Gamut mapping then pulls them back, shifting hue and wasting vividness in the mid tones.
- **The same lightness positions for every hue.** A yellow and a blue at "500" differ wildly in perceived lightness and contrast.

### [03.4]-[REPLACEMENT]

`Scale.solve(seed, { backdrops, targets, gamut?, shift? })` (b1596bc264, 6469fa3a50):
- **Requirements are the input:** contrast targets under WCAG 2.1 and APCA together, against every backdrop the tones sit on.
- **The tones are the solved output,** stopping at the engine's precision.
- **Chroma** is the seed's share of the gamut boundary at each lightness and hue.
- **Hue shift** is an optional parameter.
- **The step count** equals the number of targets.
- **`at(level)`** returns the tone that meets a requirement, or none when it can't be reached. The scale never claims a contrast it doesn't have.

The old file held 14 literal constants. The new one states only the lightness ends 0 and 1, a 0.5 midpoint for a one-sample gradient, and a default shift of 0.

## [04]-[FAMILIES]

| Family | Examples found this session | Why it fails | The form that replaces it |
| :-- | :-- | :-- | :-- |
| Literal snapshots of a rule | Scale steps; the scheme's 36-step lightness ladder; tui's role table mapping each role to `'panel'`; hand-written ANSI palette ranges; 60 distinct rem values, 5 z-indexes and 5 breakpoints in portfolio CSS; `120ms ease-out` in web-ui; vector's separate precision and arc tolerance beside a 1/1000 flattening tolerance | It freezes one decision without its reason, can't adapt, and every value drifts on its own | State the rule and its inputs, then derive: contrast solving, the xterm cube formula, a fluid type scale, tolerance relations, theme scales |
| Presentation hardcoded in libraries | dialog.ts placement, zIndex and spacing; toast.ts `right: 1, bottom: 1, zIndex: 1`; widths as raw props | The library takes taste decisions callers can't change, and overlays collide | Theme tokens for presentation; layer and placement services for overlays; size bounds from the viewport |
| Visual shells without behavior | The Dialog; the image viewer advertising arrow keys with no key handler; an SSE client that ended on a dropped connection | It looks finished and fails the moment a user interacts | Behavior first: the APG contract, typed results, reconnect semantics, each proven with a run |
| Strings deciding behavior | Raw `Sec-Fetch-Site` compares; 57 color-space name strings; four MIME regex copies; `members[3]` position reads; the renderer's `'rgba' \| 'argb'`; string-joined cache keys | Typos compile, cases are never exhaustive, and the logic is spread across call sites | Decode once at the boundary into a typed value or tagged union, and use keyed tables or exhaustive matches |
| Illegal states representable | `canSign` beside `sign`; an upload held as 7 loose fields plus a module-level Map; pdf-sheet's 3 fields for one state; deduplication answering an in-flight duplicate with success, which lost events; getters returning fresh values, which broke equality | Invalid combinations reach runtime, and race conditions lose data | Tagged unions over valid states; construction through a schema; methods instead of fresh-value getters |
| Hand-rolling what a platform or package does | MIME parsing (4 copies); problem titles (5 copies); Retry-After parsing; retrying every 4xx; an IP network parser; the protocol from `toURL`; JSON through `fromJsonString(Unknown)`; queue and dedup loops copying `PersistedQueue`; redirect policy (4 copies) | It's weaker than the real member, and each copy carries its own defects | Read the declaration and call the member directly; `@rasm/http` only where Effect has no member |
| Wrong boundaries and coupling | Hosting giving every app the auth services; media depending on pdf; the GPS strip living in product code; `node:` imports in isomorphic libraries breaking UXP and browser bundles; chat picking the platform HTTP layer; the theme threaded by argument | Packages can't be used apart, and a change in one breaks another | Compose by layer only where declared; one field per package; Node-only code behind `.node.ts`; services read from context |
| Removing capability because nothing reads it | Resume, progress and abort-on-failure dropped from uploads; tracing removed with mount options; gamut projections and spline interpolation dropped by color phase 1 | The owner's standing rule forbids it, and capability disappears silently | Rebuild the capability in the new shape |
| Structure and naming | One-file folders (tui patterns/, runtime/, testing/ and theme/; adobe events/ and export/; iconography node/); coined names (wire, patterns, paper, contracts); grab-bag packages (vite, media); `Object.assign(probe, {...})` bundling unrelated tools onto a function | Nobody can find a concept, and names hide what the code is | Field terms; folders for categories of two or more files; one concept per package; statics only where they're the concept's own operations |
| Process failures | Half-applied refactors that broke the Nx graph for every agent (worker imports, plugin.ts, the `./problem` export, the pdf vite move); report claims taken as proof; cosmetic swaps to satisfy a checker (`Result.getOrThrow(decodeResult)`); tests contorted to obey a wrong rule | Every agent gets blocked, defects are hidden, and quality only appears to rise | Change a declaring module and every importer in one step; prove with runs; rebuild wrong checkers |

## [05]-[APPLICATION]

Each family in `[04]` is a finding in any review, and every new module answers the three questions of `[01]` before it is written:
- Component SDKs (terminal and web) provide one overlay layer host, behavioral primitives on it, presentation from theme tokens, and one component model reading services from context
- Contracts for new packages specify behavior and degrees of freedom; a contract describing a styled shell or a frozen value list is refused before code exists
