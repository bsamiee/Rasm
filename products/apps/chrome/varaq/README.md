# [VARAQ]

Varaq is a Chrome extension: one held shortcut switches tabs in most recent order, with a preview of each.

## [01]-[USE]

Varaq's shortcuts open a frosted glass panel over the page holding keyboard focus:
- Varaq binds `Option+Tab` and `Option+Shift+Tab` on macOS, and `Alt+Q` and `Alt+Shift+Q` on systems that reserve `Alt+Tab`
- Installs that leave a Varaq shortcut unassigned open `chrome://extensions/shortcuts`
- `chrome://extensions/shortcuts` refuses Tab as a typed key, and a cleared `Option+Tab` returns once Varaq is removed and added again
- First presses select the previous tab, each further press steps through recent order, and releasing the modifier switches
- Backward presses step the other way, starting at the oldest tab
- Presses before the panel draws each count as one step
- Taps released before the panel draws switch straight to the target tab without flashing
- Toolbar button presses open the panel latched with no modifier held
- Keys typed before a latched panel draws arrive in its field, and `Escape` in that moment closes it
- Shortcuts and toolbar button presses over a page Chrome keeps from extensions open the latched vertical popup, or switch MRU directly when it cannot open:
  - `chrome://`, Chrome Web Store, `view-source:`, and other extensions' pages
  - `file:` pages while Allow access to file URLs is off
- Focus in the address bar, developer tools, other browser UI, a non-HTML document (SVG, XML), or a full-screen video or frame degrades Varaq to MRU switching without trapping keys
- Held releases on Windows are known from Chromium's source alone

Switcher supports Type-to-Latch filtering, search scopes, Split View, Recently Closed tabs, and an inline Action Sheet:
- Typing letters, digits, or symbols while holding the modifier latches the panel and filters by active keyboard layout, for as long as the modifier stays down
- Clicking the search bar latches the panel too
- Pressing `Alt+Tab` while latched in overlay mode unlatches back into held cycling; in popup mode the panel stays latched
- `Escape` closes the panel in a single stage (or closes the `⌘K` Action Sheet when open), restoring focus to the prior page element
- `Enter` or a card click switches to the selected tab (or restores a selected closed tab); `⌘1–9` (`Ctrl+1–9`) jumps directly to slots 1–9
- `Tab`, `Down`, `Shift+Tab`, and `Up` step through matching cards
- `Left` and `Right` step in reading direction while the query is empty or held, and move the caret otherwise
- Search ranks tabs across title, host, group title, and URL path with recency bias
- Search scopes:
  - `/w` current window, `/a` audio or muted, `/p` pinned, `/g` grouped
  - `/dup` duplicates, `/z` asleep, `/c` recently closed tabs from Chrome Sessions, those of closed windows included
- `Alt+Enter` (`⌥⏎`) opens the selected tab beside the current tab in Chrome Split View when eligible, or separates an existing Split View
- Coupled Split View pairs draw a connecting bridge indicator
- `⌘K` (`Ctrl+K`) toggles the inline Action Sheet inside the width-locked panel
- Action Sheet holds `switch`/`restore`, `Split View`, `mute`, `pin`, `duplicate`, `sleep`, `copy URL`, and `close`, and names the copy key on pages that keep the clipboard from it
- Direct shortcuts act on the selected card:
  - `Backspace`/`Delete` closes in held mode, and `Ctrl+W`/`⌘⌫` on macOS or `Ctrl+Shift+Backspace` on Windows and Linux closes in any mode, as Chrome keeps `Ctrl+W` there
  - `Ctrl+M` mutes, `Ctrl+P` pins, `Ctrl+D` duplicates, and `Ctrl+S` puts to sleep
  - `⌘C` (`Ctrl+C`) copies the URL on every page, or the text selected in the query
- Clicks outside the panel and focus leaving the overlay close it; keys composed by an input method do not trigger shortcuts

Cards list open tabs of every normal window in most recent order (or recently closed tabs under `/c`):
- Tabs visited since Chrome started come first in visit order, then tabs by Chrome's last access time; switching to another window focuses it
- Cards show a WebP preview captured in the background, paired with favicon, pin, audio/muted badge, group color dot, and sleep icon
- Overflow beyond the visible focus strip renders zero-shift edge chips (`‹ N` / `N ›`) that page through off-screen cards on click
- Incognito windows run in split mode with isolated history, previews, and dark glass appearance

Panels derive their palette from `@rasm/color` in the service worker and follow Chrome and OS preferences:
- Options configure the panel seed color and the ring and caret accent color, show changes made elsewhere, and say when Chrome did not save one
- Service worker solves the glass and scrim of its color scheme for contrast ahead of time and keeps their tokens in session storage
- Panels maintain constant visual size across page zoom levels and track live zoom changes while open
- Layouts mirror in right-to-left languages while tab titles keep their own direction
- `prefers-reduced-transparency` uses opaque glass and scrim fills
- `prefers-contrast: more` and `forced-colors: active` switch to system colors and borders
- `prefers-reduced-motion` disables transitions

## [02]-[NOTICES]

Extension icons draw glyph `stack` of Phosphor Icons, under MIT License, Copyright (c) 2023 Phosphor Icons. Switcher UI icons use Material Symbols Rounded (`@material-symbols/svg-400`), under Apache License 2.0.
