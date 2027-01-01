# [RAHI]

Press one shortcut, type an address or search, and press `Enter`. Rahi opens the result in a new tab and sends searches to Chrome's search engine.

## [01]-[SETUP]

Chrome reserves its New Tab shortcut until you assign it. In Rahi's options, select Open Chrome's shortcuts. Find Rahi, select the field for Open the command bar, and press `Ctrl+T` (`Command+T` on a Mac) or another shortcut. Change it any time at `chrome://extensions/shortcuts`.

To change the shortcut for closing tabs, select Close the highlighted tab in Rahi's options and press the new shortcut. You can also choose whether new tabs open at the end of the tab strip or beside the current tab, inside its group.

## [02]-[USE]

The address field opens over the current page. Type straight away. Results expand below the field while it stays in place. Press `Escape` or click outside to dismiss the bar.

The shortcut works on pages where Chrome lets extensions run. On protected pages such as New Tab and the Chrome Web Store, the shortcut leaves the page untouched.

With the field empty, select New Tab, an open tab, or a frequently visited site. With text in the field, the first row shows what `Enter` opens.

Highlight an open tab to see Close tab and its shortcut in the footer. Click Close tab, press the shortcut, or press `Mod+K` and choose Close tab. Closing another tab keeps your search in place. Closing the current tab also dismisses the bar.

Matching behavior:
- Addresses include explicit schemes, `localhost`, IP addresses, hosts with ports or paths, and domains (`linear.app`)
- Unrecognized domains (`notes.txt`) list search first and address second
- Rows below the typed result list matching tabs, bookmarks, and history pages
- Tab matching checks titles, hosts, addresses, and initials

Shortcuts:

| [INDEX] | [KEY]                        | [ACTION]                                          |
| :-----: | :--------------------------- | :------------------------------------------------ |
|  [01]   | `Enter`                      | Open new tab or switch to highlighted tab         |
|  [02]   | `Mod+Enter`                  | Open new tab in background                        |
|  [03]   | `Mod+Backspace`              | Close highlighted tab (default shortcut)          |
|  [04]   | `Mod+K`                      | Show actions for highlighted row                  |
|  [05]   | `↑`, `↓`, `Ctrl+P`, `Ctrl+N` | Move through rows                                 |
|  [06]   | `Alt+↑`, `Alt+↓`             | Jump between groups                               |

`Mod` means `Command` on a Mac and `Ctrl` elsewhere. From an app window, new tabs open in the last focused browser window. Incognito windows list and open only Incognito tabs.

Rahi follows light or dark theme, writing direction, reduced motion, reduced transparency, increased contrast, and forced colors.

## [03]-[NOTICES]

Icons use Material Symbols Rounded (`@material-symbols/svg-400`, Apache License 2.0). Top-level domains come from the Public Suffix List (Mozilla Public License 2.0) through `tldts-icann` (MIT).
