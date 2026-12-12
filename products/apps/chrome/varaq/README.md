# [VARAQ]

Varaq is a Chrome extension: one held shortcut switches tabs in most recent order, with a preview of each.

## [01]-[USE]

Varaq's shortcuts open a frosted glass monolith over the page holding keyboard focus:
- Varaq binds `Option+Tab` and `Option+Shift+Tab` on macOS, and `Alt+Q` and `Alt+Shift+Q` on systems that reserve `Alt+Tab`
- Installs that leave a Varaq shortcut unassigned open `chrome://extensions/shortcuts`
- `chrome://extensions/shortcuts` refuses Tab as a typed key, and a cleared `Option+Tab` returns once Varaq is removed and added again
- First presses select the previous tab, each further press steps through recent order, and releasing the modifier switches
- Backward presses step the other way, starting at the oldest tab
- Rapid taps within 15 ms coalesce without resetting the 80 ms arm delay or dropping a step, and taps released before the panel draws switch straight to the target tab without flashing
- Toolbar button presses open the panel latched with no modifier held
- On pages that cannot host content scripts (`chrome://`, Chrome Web Store, `view-source:`, other extensions' pages, or `file:` while Allow access to file URLs is off), the shortcut opens the vertical latched popup fallback (`popup.html`), degrading to direct MRU switching if the popup cannot open
- When focus rests in the address bar, developer tools, or other browser UI, or on non-HTML documents (SVG/XML), Varaq degrades straight to MRU switching without trapping keystrokes
- Held releases on Windows are known from Chromium's source alone

The switcher supports Type-to-Latch filtering, search scopes, Split View, Recently Closed tabs, and an inline Action Sheet:
- Typing any printable letter, digit, or symbol while holding the modifier latches the panel and filters using the active keyboard layout; clicking the search bar also latches
- Pressing `Alt+Tab` while latched in overlay mode unlatches back into held cycling; in popup mode the panel stays latched
- `Escape` closes the panel in a single stage (or closes the `⌘K` Action Sheet when open), restoring focus to the prior page element
- `Enter` or a card click switches to the selected tab (or restores a selected closed tab); `⌘1–9` (`Ctrl+1–9`) jumps directly to slots 1–9
- `Tab`, `Down`, `Shift+Tab`, and `Up` step through matching cards; `Left` and `Right` step in reading direction while the query is empty or held, and move the caret otherwise
- Search ranks tabs across title, host, group title, and URL path with recency bias, and supports scopes `/w` (current window), `/a` (audio/muted), `/p` (pinned), `/g` (grouped), `/dup` (duplicates), `/z` (asleep), and `/c` (recently closed tabs via Chrome Sessions)
- `Alt+Enter` (`⌥⏎`) opens the selected tab alongside the current tab in Chrome Split View when eligible, or separates an existing Split View; coupled Split View pairs render a connecting bridge indicator
- `⌘K` (`Ctrl+K`) toggles the inline Action Sheet (`switch`/`restore`, `Split View`, `mute`, `pin`, `duplicate`, `sleep`, `copy URL`, `close`) inside the width-locked monolith
- Direct shortcuts act on the selected card: `Backspace`/`Delete` closes in held mode, `Ctrl+W`/`⌘⌫` closes in any mode, `Ctrl+M` mutes, `Ctrl+P` pins, `Ctrl+D` duplicates, `Ctrl+S` puts to sleep, and `⌘C` copies the URL when the query is empty
- Clicks outside the monolith and focus leaving the overlay close it; keys composed by an input method do not trigger shortcuts

Cards list open tabs of every normal window in most recent order (or recently closed tabs under `/c`):
- Tabs visited since Chrome started come first in visit order, then tabs by Chrome's last access time; switching to another window focuses it
- Cards show a WebP preview captured in the background, paired with favicon, pin, audio/muted badge, group color dot, and sleep icon
- Overflow beyond the visible focus strip renders zero-shift edge chips (`‹ N` / `N ›`) that page through off-screen cards on click
- Incognito windows run in split mode with isolated history, thumbnails, and dark glass appearance

Panels derive their palette from `@rasm/color` in the service worker and follow Chrome and OS preferences:
- Options configure the panel seed color and the ring/caret accent color; the service worker precomputes contrast-verified `Material.glass` and `Material.scrim` tokens into session storage
- Panels maintain constant visual size across page zoom levels and track live zoom changes while open
- Layouts mirror in right-to-left languages while tab titles keep their own direction
- `prefers-reduced-transparency` uses opaque glass and scrim fills, `prefers-contrast: more` and `forced-colors: active` switch to system colors and borders, and `prefers-reduced-motion` disables transitions

## [02]-[NOTICES]

Extension icons draw glyph `stack` of Phosphor Icons, under MIT License, Copyright (c) 2023 Phosphor Icons. Switcher UI icons use Material Symbols Rounded (`@material-symbols/svg-400`), under Apache License 2.0.
