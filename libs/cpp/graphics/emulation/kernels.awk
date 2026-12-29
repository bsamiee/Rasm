# --- [OPERATIONS] -----------------------------------------------------------------------

function within(text, name, first, at, depth, letter) {
    first = index(text, name "(") + length(name) + 1
    depth = first > length(name) + 1
    for (at = first; depth > 0 && at <= length(text); ++at) {
        letter = substr(text, at, 1)
        depth += (letter == "(") - (letter == ")")
    }
    return at > first ? substr(text, first, at - first - 1) : ""
}

function declared(text, name) {
    name = text
    sub(/^.*\]\] *(void|auto) +/, "", name)
    return substr(name, 1, match(name, /[<(]/) - 1)
}

function registered(form, called, name) {
    return "template struct metal::emulation::Registered_kernel<[] { " called "(); }, " name ", " (reads[form] ? "true" : "false") ", " (sizes[form] != "" ? sizes[form] : "0") ">;"
}

function listed(row) {
    if (library || !marked) {
        print row
    }
}

function read_kernel(text, templated, form, name, called) {
    form = declared(text)
    name = within(text, "host_name")
    if (text ~ /;$/) {
        called = within(text, "decltype")
        if (called == "") {
            called = substr(text, index(text, form "<"))
            called = substr(called, 1, index(called, ">("))
        }
        listed(registered(substr(called, 1, index(called, "<") - 1), called, name))
        return
    }
    sizes[form] = within(text, "required_threads_per_threadgroup")
    sub(/^.*kernel[^]]*\]\]/, "", text)
    reads[form] = sizes[form] != "" || text ~ /threadgroup|simdgroup|quadgroup|thread_execution_width/
    if (!templated) {
        plain[++count] = registered(form, form, name != "" ? name : "\"" form "\"")
    }
}

function print_constant(text, name, value, at) {
    if (text ~ /;$/ && text !~ /^[^={]*[&*(]/) {
        value = index(text, " = ")
        name = substr(text, 1, value - 1)
        sub(/^.* /, "", name)
        if (value && name !~ /\[/ && follows_pass(substr(text, value + 3))) {
            stated[name] = 1
            sub(/constant_space /, "inline thread_local ", text)
            held[1] = substr(text, 1, index(text, " = ") - 1) "{}; static metal::emulation::Registered_value registered_" name "{[] { " substr(text, index(text, name " = ")) " }};"
            for (at = 2; at <= lines; ++at) {
                held[at] = ""
            }
        }
        sub(/constant_space /, "constexpr ", held[1])
    }
    for (at = 1; at <= lines; ++at) {
        print held[at]
    }
}

function read_as_lanes(member, name) {
    if (member ~ /^ +[A-Za-z_][^()=]* ([xyzw][xyzw]+|[rgba][rgba]+) *;$/) {
        name = member
        gsub(/^ +| *;$/, "", name)
        match(name, /[a-z]+$/)
        member = member " auto get_" substr(name, RSTART) "() const -> const " substr(name, 1, RSTART - 2) "& { return " substr(name, RSTART) "; }"
    }
    return member
}

function swizzled(line, output, member) {
    while (match(line, /"([^"\\]|\\.)*"|\.([xyzw]{2,4}|[rgba]{2,4})/)) {
        member = substr(line, RSTART, RLENGTH)
        output = output substr(line, 1, RSTART - 1)
        line = substr(line, RSTART + RLENGTH)
        output = output (member ~ /^\./ && line !~ /^[A-Za-z0-9_(]|^ *([-+*\/%|&^]|<<|>>)?=([^=]|$)/ ? ".get_" substr(member, 2) "()" : member)
    }
    return output line
}

function after_head(line, at, open_angles, letter) {
    if (line !~ /^ *template *</) {
        return 1
    }
    for (at = index(line, "<"); at <= length(line); ++at) {
        letter = substr(line, at, 1)
        open_angles += (letter == "<") - (letter == ">")
        if (!open_angles) {
            return at + 1
        }
    }
    return at
}

function told_apart(line, called, at, repeats) {
    match(called, /\)[^()]*[{;]/)
    called = substr(called, 1, RSTART + RLENGTH - 2)
    sub(/ *->[^()]*$/, "", called)
    gsub(/constant_space/, "const", called)
    gsub(/ +/, " ", called)
    gsub(/\( /, "(", called)
    gsub(/const const/, "const", called)
    for (repeats = defined[place[nested], head, called]++; repeats > 0; --repeats) {
        at = after_head(line)
        while (match(substr(line, at), /^ *\[\[[^]]*\]\] *|^ +/)) {
            at += RLENGTH
        }
        line = substr(line, 1, at - 1) "__attribute__((enable_if(true, \"another address space\"))) " substr(line, at)
    }
    return line
}

function release(at, opened, kind) {
    for (at = 1; at <= size; ++at) {
        printf "%s%s", pieces[at], at < size ? "\n" : line_end
    }
    opened = gsub(/\{/, "&", unit) - gsub(/\}/, "&", unit)
    gsub(/alignas\([^()]*\)|__attribute__\(\([^{]*\)\)/, "", unit)
    kind = unit ~ /(^|> ) *(typedef )?(struct|union|class) [^()]*\{ *$/ ? "record" : unit ~ /^ *((inline )?namespace|extern "C") *[^()]*\{ *$/ ? "namespace" : ""
    for (; opened > 0; --opened) {
        scope[++nested] = kind
        place[nested] = ++places
    }
    nested += opened
    size = 0
    unit = ""
}

function scan_each(line, at, start, letter, braces, parens) {
    line_end = ""
    start = 1
    for (at = 1; at < length(line); ++at) {
        letter = substr(line, at, 1)
        braces += (letter == "{") - (letter == "}")
        parens += (letter == "(") - (letter == ")")
        if (!braces && !parens && (letter == ";" || letter == "}" && substr(line, at + 1) !~ /^ *[;,)]/)) {
            scan(substr(line, start, at + 1 - start))
            start = at + 1
        }
    }
    line_end = "\n"
    scan(substr(line, start))
}

function scan(line, core, plain_text) {
    core = substr(line, after_head(line))
    if (!size && (scope[nested] == "" || core !~ /^ *[A-Za-z_~\[][^=;{]*\(/ || core ~ /^ *(static_assert|requires|else|return)\y/ || open || core ~ /\[\[[^]]*kernel/)) {
        head = core ~ /^ *(requires.*)?$/ ? head line : ""
        pieces[size = 1] = scope[nested] == "record" ? read_as_lanes(line) : line
        unit = line
        release()
        return
    }
    pieces[++size] = line
    unit = unit " " line
    plain_text = unit
    while (gsub(/\([^()]*\)/, "", plain_text)) {
    }
    if (plain_text ~ /\)/ && plain_text !~ /\(/) {
        release()
        return
    }
    if (plain_text ~ /\(/ || !match(plain_text, /[{;]/)) {
        return
    }
    if (scope[nested] == "record" || substr(plain_text, RSTART, 1) == "{") {
        pieces[1] = told_apart(pieces[1], unit)
    }
    head = ""
    release()
}

function follows_pass(text, words, count_of, at) {
    count_of = split(text, words, /[^A-Za-z0-9_]+/)
    for (at = 1; at <= count_of; ++at) {
        if (words[at] in stated) {
            return 1
        }
    }
    return 0
}

# --- [KEYWORDS] -------------------------------------------------------------------------

{ sub(/\r$/, "") }

!system_header && !/^#/ && /\.([xyzw][xyzw]|[rgba][rgba])/ { $0 = swizzled($0) }

!system_header && /function_constant\(/ {
    gsub(/, *function_constant\([^][]*\)\]\]/, "]]")
    gsub(/\[\[function_constant\([^][]*\), */, "[[")
}

!system_header && match($0, /^ *(template *(<[^>]*>)? *)?(\[\[[^]]*\]\] *)*(kernel|vertex|fragment) +/) {
    stage = substr($0, 1, RLENGTH)
    sub(/ +$/, "", stage)
    sub(/[a-z]+$/, "[[&]] ", stage)
    $0 = stage substr($0, RLENGTH + 1)
}

!system_header && /^ *template +\[\[/ { gsub(/\]\] +kernel +/, "]] [[kernel]] ") }

# --- [CONSTANTS] ------------------------------------------------------------------------

/^constant_space .*\[\[function_constant\(/ {
    name = substr($0, 1, index($0, " [[") - 1)
    sub(/^.* /, "", name)
    stated[name] = 1
}

/^constant_space / && !/\[\[/ {
    declaring = 1
    declaration = ""
    lines = 0
    depth = 0
}

declaring {
    held[++lines] = $0
    depth += gsub(/\{/, "&") - gsub(/\}/, "&")
    sub(/^ +/, "")
    declaration = declaration (lines > 1 ? " " : "") $0
    if (/;$/ && depth == 0 || /\{$/ && declaration !~ /=/) {
        declaring = 0
        print_constant(declaration)
    }
    next
}

# --- [DECLARATIONS] ---------------------------------------------------------------------

BEGIN {
    scope[nested = 0] = "namespace"
    line_end = "\n"
}

/^#/ {
    if (size) {
        release()
    }
}

/^# [0-9]/ { system_header = / 3( 4)?$/ }

/^#/ || system_header { print }

!/^#/ && !system_header {
    if (!size && scope[nested] != "" && /[;}] *[A-Za-z_~\[][^;]*\(/) {
        scan_each($0)
    } else {
        scan($0)
    }
}

# --- [KERNELS] --------------------------------------------------------------------------

/^#/ {
    marked = 1
    library = library || /metal_kernels"/
    next
}

/^[ \t]*$/ { next }

!open && /^ *template .*;$/ && /\[\[[^]]*kernel[^]]*\]\]/ {
    total = split($0, statements, ";")
    for (at_statement = 1; at_statement < total; ++at_statement) {
        if (statements[at_statement] ~ /\[\[[^]]*kernel/) {
            read_kernel(statements[at_statement] ";", 0)
        }
    }
    previous = $0
    next
}

!open && /\[\[[^]]*kernel[^]]*\]\]/ {
    open = 1
    statement = ""
    templated = $0 ~ /^ *template *</ || previous ~ /^ *template *</
}

open {
    statement = statement $0 " "
    if (match(statement, /[{;]/)) {
        read_kernel(substr(statement, 1, RSTART), templated)
        open = 0
    }
}

{ previous = $0 }

END {
    for (at = 1; at <= count; ++at) {
        listed(plain[at])
    }
}
