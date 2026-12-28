local List, path, stringify, text = pandoc.List, pandoc.path, pandoc.utils.stringify, pandoc.text

local grammars = { metal = 'cpp' }
local symbols = List({ '.NET', 'C#', 'C++' })
local folder = path.directory(PANDOC_STATE.input_files[1])

-- --- [SPELLING] ------------------------------------------------------------------------

local function key(word)
    return (text.upper(word):gsub('%+', 'P'):gsub('#', 'SHARP'):gsub('^%.', 'DOT'):gsub('[^%w]', ''))
end

local function trimmed(word)
    return (word:gsub('^[%(%[{"\'“‘]+', ''):gsub('[%)%]}"\'”’,;:!?.]+$', ''):gsub('’s$', ''):gsub("'s$", ''))
end

local function spellings(document)
    local counts = {}
    local function count(form)
        local forms = counts[key(form)] or {}
        forms[form] = (forms[form] or 0) + 1
        counts[key(form)] = forms
    end
    document:walk({
        Header = function() return {} end,
        Table = function(element)
            element.head.rows = {}
            return element
        end,
    }):walk({
        Inlines = function(inlines)
            local before, opening = nil, true
            for _, inline in ipairs(inlines) do
                local word = inline.t == 'Str' and trimmed(inline.text) or ''
                local form = opening and word:find('^%u%l*$') and text.lower(word) or word
                local _ = word ~= '' and (not opening or form == word) and count(form)
                local _ = word ~= '' and before and count(before .. ' ' .. form)
                local ends = inline.t == 'Str' and inline.text:find('[%p]$') ~= nil
                before = inline.t == 'Space' and before or word ~= '' and not ends and form or nil
                opening = ends and inline.text:find('[.:!?]$') ~= nil or opening and inline.t == 'Space'
            end
        end,
    })
    symbols:map(function(symbol) counts[key(symbol)] = { [symbol] = math.huge } end)
    return function(name)
        local best, most = nil, 0
        for form, count in pairs(counts[name] or {}) do
            local evident = count > 1 or not form:find('^%u%l+$')
            local better = evident and (count > most or count == most and form > best)
            best, most = better and form or best, better and count or most
        end
        return best
    end
end

local function labeler(spelling)
    local function spelled(words)
        local compound = List({ 3, 2 }):filter(function(size) return size <= #words and (spelling(table.concat(words, '', 1, size)) or ''):find('[^%w]') end)[1] or 1
        local form = spelling(table.concat(words, '', 1, compound)) or text.lower(words[1])
        return #words == compound and form or form .. ' ' .. spelled({ table.unpack(words, compound + 1) })
    end
    return function(token)
        local words = {}
        for word in token:gmatch('[^_%s]+') do
            words[#words + 1] = word
        end
        local label = spelled(words)
        local first = label:match('^%S+')
        return first == text.lower(first) and text.upper(text.sub(label, 1, 1)) .. text.sub(label, 2) or label
    end
end

-- --- [ELEMENTS] ------------------------------------------------------------------------

local function code(block)
    block.classes = block.classes:map(function(language) return grammars[language] or language end)
    return block
end

local function link(inline)
    local page, anchor = inline.target:match('^([^:#]+)%.md(.*)$')
    inline.target = page and path.exists(path.join({ folder, page .. '.html' })) and page .. '.html' .. anchor or inline.target
    return inline
end

local function heading(label)
    return function(header)
        local number, token = stringify(header):match('^%[([%d.]+)%]%-%[(.+)%]$')
        local title = pandoc.Link(token and label(token) or header.content, '#' .. header.identifier)
        header.content = header.level == 2 and number and { pandoc.Span(number, { class = 'num' }), pandoc.Space(), title } or { title }
        return header
    end
end

local function grid(label)
    return function(element)
        local first = stringify(element.head.rows[1].cells[1].contents) == '[INDEX]' and 2 or 1
        local function row(cell)
            return function(line)
                return pandoc.Row(List({ table.unpack(line.cells, first) }):map(cell), line.attr)
            end
        end
        local function title(cell)
            local token = stringify(cell.contents):match('^%[(.+)%]$')
            return pandoc.Cell(token and { pandoc.Plain(label(token)) } or cell.contents)
        end
        local function value(cell)
            return pandoc.Cell(cell.contents)
        end
        element.colspecs = List({ table.unpack(element.colspecs, first) }):map(function() return { pandoc.AlignDefault } end)
        element.head.rows = List(element.head.rows):map(row(title))
        element.bodies[1].body = List(element.bodies[1].body):map(row(value))
        return pandoc.Div(element, { class = 'grid' })
    end
end

local function references(paragraph)
    local links = paragraph.content:filter(function(inline) return inline.t == 'Link' end)
    local others = paragraph.content:filter(function(inline) return inline.t ~= 'Link' and (inline.t ~= 'Str' or inline.text:find('%w')) and inline.t ~= 'Space' end)
    return #links > 0 and #others == 0 and pandoc.Div(paragraph, { class = 'sources' }) or paragraph
end

-- --- [COMPOSITION] ---------------------------------------------------------------------

function Pandoc(document)
    local label = labeler(spellings(document))
    local title = stringify(document.blocks[1]):match('^%[(.+)%]$')
    document.meta.title = label(title)
    document.blocks:remove(1)
    return document:walk({ CodeBlock = code, Header = heading(label), Link = link, Para = references, Table = grid(label) })
end
