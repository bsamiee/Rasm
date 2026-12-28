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

function instantiated(text, form, called) {
    called = within(text, "decltype")
    if (called == "") {
        called = substr(text, index(text, form "<"))
        called = substr(called, 1, index(called, ">("))
    }
    return called
}

function registered(form, called, name) {
    return "template struct metal::emulation::Registered_kernel<[] { " called "(); }, " name ", " (reads[form] ? "true" : "false") ", " (sizes[form] != "" ? sizes[form] : "0") ">;"
}

function listed(row) {
    if (library || !marked) {
        print row
    }
}

function read_kernel(text, templated, form, name) {
    form = declared(text)
    name = within(text, "host_name")
    if (text ~ /;$/) {
        form = text ~ /decltype\(/ ? substr(within(text, "decltype"), 1, index(within(text, "decltype"), "<") - 1) : form
        listed(registered(form, instantiated(text, form), name))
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
            sub(/constant_space /, "static thread_local ", text)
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

function follows_pass(text, words, count_of, at) {
    count_of = split(text, words, /[^A-Za-z0-9_]+/)
    for (at = 1; at <= count_of; ++at) {
        if (words[at] in stated) {
            return 1
        }
    }
    return 0
}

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

# --- [MEMBERS] --------------------------------------------------------------------------

{
    opened = gsub(/\{/, "&") - gsub(/\}/, "&")
    print record[nested] && opened == 0 ? read_as_lanes($0) : $0
    nested += opened
    if (opened > 0) {
        opening = $0
        gsub(/alignas\([^()]*\)|__attribute__\(\([^{]*\)\)/, "", opening)
        record[nested] = opening ~ /^ *(typedef |template <[^>]*> *)?(struct|union|class) [^()]*\{$/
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
