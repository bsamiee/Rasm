# [RAHI]

Rahi is a Chrome extension: one shortcut opens a command bar over the page, and what is typed becomes the next tab.

## [01]-[USE]

Rahi has two commands and a toolbar button:
- `Open the command bar for a new tab` suggests `Ctrl+T`, `Command+T` on a Mac, and the toolbar button runs it too
- `Open the command bar over this tab's address` suggests `Ctrl+L`, `Command+L` on a Mac, and starts with the tab's address selected
- Chrome assigns neither key to an extension by itself, as both are its own. Rahi's options page opens on install, lists each command with its key, and opens `chrome://extensions/shortcuts`, where a key pressed in a command's field is assigned
- Chrome runs an assigned key ahead of its own New Tab and address bar. Any other key works the same way

The bar draws over the page holding keyboard focus:
- Keys typed before the bar has drawn arrive in its field, and `Escape` in that moment closes it
- A second press of the shortcut closes the bar, as does a press outside it. `Escape` clears the text, then closes
- Page hotkeys never hear what is typed, as the bar is a frame of the extension
- Pages Chrome keeps from extensions (`chrome://`, the Chrome Web Store), focus in the address bar or other browser UI, a non-HTML document and a full-screen video get the same bar as the toolbar popup
- Where neither can open, the new tab command opens Chrome's New Tab, so the key always answers

Rows follow the text:
- An empty bar lists New Tab, the tabs used last and the sites visited most
- Text Chrome would read as an address leads with that address: a scheme (`https://`, `chrome://`, `about:`), `localhost`, an IP address, a port or a path, or a host ending in a registered top-level domain (`linear.app`, `example.co.uk`)
- Any other host-shaped text (`node.js`, `notes.txt`) leads with a search and offers the address second
- A tab, bookmark or visited page whose host starts with the text comes first, ahead of the search
- Open tabs match by title, host and address with spelling slips and initials allowed, bookmarks and history as Chrome finds them
- Searches go to the search engine set in Chrome

Keys act on the highlighted row:
- `Enter` opens it in a new tab, or in the current tab under the address command. A tab row switches to its tab and window
- `Mod+Enter` opens in a background tab, `Shift+Enter` in a new window, `Alt+Enter` in the current tab, or in a new tab under the address command
- `Mod+Backspace` on an empty field closes the highlighted tab, and the bar stays open
- `Mod+K` lists what the highlighted row offers
- `ArrowDown`, `ArrowUp`, `Ctrl+N` and `Ctrl+P` step through rows, and `Alt` with an arrow jumps a group

Tabs open where they belong:
- New tabs open in the window the bar was opened in, or the last focused normal window when that one is a popup or app window
- Options choose the end of the tab strip, as Chrome's own New Tab does, or the place beside the current tab, inside its group
- Incognito windows run a bar of their own, which lists and opens Incognito tabs alone

The bar follows Chrome and system preferences:
- Light and dark themes, page zoom, and right-to-left languages
- `prefers-reduced-motion` drops its movement, `prefers-reduced-transparency` fills its glass, and `prefers-contrast: more` and `forced-colors: active` switch to system colors

## [02]-[NOTICES]

Bar icons use Material Symbols Rounded (`@material-symbols/svg-400`), under Apache License 2.0. Top-level domains come from the Public Suffix List, under Mozilla Public License 2.0, through `tldts-icann`, under the MIT License.
