# [VARAQ]

Varaq is a Chrome extension: one held shortcut switches tabs in most recent order, with a preview of each.

## [01]-[USE]

Varaq's shortcuts open one panel over the page holding the keyboard:
- Varaq binds `Option+Tab` and `Option+Shift+Tab` on macOS, and `Alt+Q` and `Alt+Shift+Q` on systems that hold `Alt+Tab` themselves
- Installs that leave a Varaq shortcut unassigned open `chrome://extensions/shortcuts`
- `chrome://extensions/shortcuts` refuses Tab as a typed key, and a cleared `Option+Tab` returns once Varaq is removed and added again
- First presses select the previous tab, each further press the next one in recent order, and letting go of the modifier switches
- Backward presses step the other way, starting at the oldest tab
- Taps released before the panel draws switch to the previous tab
- Taps released before Chrome runs Varaq's script in the page leave the panel open, and Enter, a click, or a further held press switches
- Toolbar button presses open the panel pinned, with nothing held
- First keys or pointer moves without a modifier pin an open panel
- Held releases on Windows are known from Chromium's source alone

Presses switch at once and draw no panel where no page can follow a held key:
- Keyboard focus rests in the address bar, developer tools, or other browser interface
- Pages refuse extensions (`chrome://` pages, the Chrome Web Store, other extensions' pages, `view-source:` pages)
- Pages cannot load the panel (pages under a CSP `sandbox` rule, SVG and other XML documents)
- `file:` pages, while Allow access to file URLs is off on Varaq's details page

Panels take these keys and pointer actions:
- Letters and digits typed with the modifier held pin the panel and filter by the letter the keyboard layout draws on that key
- Filters rank tabs by title and host, tolerate typing mistakes, and announce how many tabs match
- Enter switches to the selected tab, and Escape clears a filter, then closes the panel
- Tab, Down, and Shift+Tab, Up step through the tabs shown
- Right and Left step in reading direction while the filter is empty, and move its caret otherwise
- Pointers select a card they move over, and a click on a card switches to its tab
- Clicks beside the cards and focus leaving the panel close it, and the page gets its focus back
- Keys an input method is composing with act on nothing else

Cards list every tab of every window, most recent first:
- Tabs visited since Chrome started come first in order of visit, then tabs in order of Chrome's own last access
- Switches to a tab in another window focus that window
- Cards show a tab's preview over its icon, or its icon and title when it was never viewed
- Previews are taken when a tab is shown, finishes loading, or is left through a Varaq shortcut
- Cards show a pin, a sound mark, their group's name in its color, and Asleep for tabs Chrome discarded or froze
- Cards that do not fit stand tilted in a stack at each end, with a count of those beyond its last
- Incognito windows hold their own order and previews, once Allow in Incognito is on

Panels follow Chrome and the system:
- Panel and bar draw in the panel color, half see-through, light or dark with Chrome's color scheme, and dark in Incognito windows
- Options set the panel color and the color of the selected card's ring and the caret
- Rings take a lighter or darker tone of that color where the scheme needs one
- Panels keep their size at any page zoom, and follow zoom changes while they show
- Layouts mirror in right-to-left languages, and titles keep their own direction
- Reduced transparency fills panel and bar solid, and more contrast and forced colors draw system colors and borders
- Reduced motion draws the panel with no transition

## [02]-[NOTICES]

Icons draw glyph `stack` of Phosphor Icons, under MIT License, Copyright (c) 2023 Phosphor Icons.
