# [MEZRAB]

Mezrab copies the current tab's URL and confirms it with a Link copied toast.

## [01]-[ACTION]

Mezrab's toolbar button and Copy link shortcut both copy the tab's URL, even when you select text in Chrome's address bar.

- Mezrab binds `Command+Shift+U` on macOS, `Alt+Shift+U` on Linux where IBus holds `Ctrl+Shift+U` for Unicode input, and `Ctrl+Shift+U` elsewhere
- If Chrome leaves Copy link unassigned at installation, Mezrab opens `chrome://extensions/shortcuts`
- If an update leaves the shortcut on Activate the extension, move it to Copy link at `chrome://extensions/shortcuts`
- Copied links keep their query, fragment, and non-ASCII characters as the URL standard serializes them
- Each first action after Chrome stops the service worker copies the tab's link

## [02]-[TOAST]

Toast fill and text match Chrome's default and Incognito themes and adjust for high contrast:

| [INDEX] | [CONDITION]               | [BACKGROUND] | [TEXT]    |
| :-----: | :------------------------ | :----------- | :-------- |
|  [01]   | Light scheme              | `#062E6F`    | `#F2F2F2` |
|  [02]   | Dark scheme               | `#ECF3FE`    | `#191B1F` |
|  [03]   | Incognito in light scheme | `#ECF3FE`    | `#191B1F` |
|  [04]   | `prefers-contrast: more`  | `CanvasText` | `Canvas`  |

Layout, appearance, and page interaction follow Chrome's toast behavior:
- Toasts draw Chrome's centered 48px pill with text 40px from the start and 16px from the end at any page zoom
- Toasts keep that size when page zoom changes while visible
- When a viewport is too narrow for the pill, toasts keep Chrome's 4px inset on each side with the full Share link button inside
- Toasts set Chrome's 13px type on a 24px line regardless of Chrome's font size setting or page CSS
- Chrome's setting for minimum font size raises that type to the configured size on the same 24px line inside the 48px pill
- Under forced colors, toasts draw a solid border (none without forced colors), a `CanvasText` link icon, and a `ButtonText` Share link icon
- Toasts enter over 300ms and leave over 150ms on Chrome's toast curves
- Under `prefers-reduced-motion: reduce`, toasts run no transition and leave the page when their timeout ends
- Toasts announce Link copied to screen readers on each action
- Toasts stay visible in their own case under page CSS that unsets every element and hides and uppercases the root element
- Toasts pass clicks on their pill to the page beneath
- Toasts show on pages that painted and continue parsing behind an unloaded script
- Without an extension API for Chrome's Copied to clipboard confirmations setting, toasts show regardless of its value
- Toasts leave the page after 4s, or after 8s with a Share link button to match Chrome's action toasts
- Repeating an action while a toast shows keeps one toast, preserves keyboard focus, and restarts its timeout
- Timeouts pause while a hovering pointer or keyboard focus rests on the Share link button and resume once both leave
- Timeouts keep running under the hover a tap leaves on screens with no hovering pointer
- Toasts stay open with their timeout paused while a share from the toast is pending and close once that share finishes
- Toast hosts leave the page DOM once their exit motion ends or Chrome cancels it

## [03]-[SHARE_LINK]

Share link buttons appear on `http:` and `https:` pages when `navigator.canShare` accepts the tab's URL and title, and stay absent in browsers without Web Share (including Linux):
- Buttons draw the 28px circle of Chrome's toast menu button, 12px after the text and 10px from the pill's end, in a 50px by 48px target
- Under a hovering pointer, buttons fade toast text color at 12.8% over their circle in 250ms
- While pressed, buttons add a 17.5% layer of toast text color over the hover layer
- Keyboard focus draws a 2px ring around the unfilled circle in the inverse color of Chrome's focus ring:
  - `#A8C7FA` in light schemes
  - `#0B57D0` in dark schemes
- Tab after a page's last field reaches the Share link button while its toast shows
- Buttons draw `ios_share` on macOS, `share_windows` on Windows, and `share` elsewhere
- Each click or Enter on a Share link button shares the tab's URL once through a system share sheet, with the page title when one is set
- Escape closes a toast while focus rests inside it and reaches the page while focus rests outside it
- Closing a toast with focus inside returns focus to the previously focused element, or to the page when focus came from outside
- Closing a toast with focus outside leaves focus where it is

## [04]-[BADGES]

When an action cannot copy or confirm a link, Mezrab draws no toast, badges the toolbar button, and sets its title to the reason:

| [INDEX] | [CONDITION]                                           | [CLIPBOARD]       | [BADGE] |
| :-----: | :---------------------------------------------------- | :---------------- | :------ |
|  [01]   | `activeTab` denies URL access (including `chrome://`) | Copies nothing    | `✕`     |
|  [02]   | Clipboard write fails                                 | Copies nothing    | `✕`     |
|  [03]   | Page refuses toast (including SVG documents)          | Keeps copied link | `✓`     |

Badges and their titles stay until the tab loads another page or a later action on that tab replaces them.
