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
    return "template struct metal::Registered_kernel<[] { " called "(); }, " name ", " (reads[form] ? "true" : "false") ", " (sizes[form] != "" ? sizes[form] : "0") ">;"
}

function read_kernel(text, templated, form, name) {
    form = declared(text)
    name = within(text, "host_name")
    if (text ~ /;$/) {
        form = text ~ /decltype\(/ ? substr(within(text, "decltype"), 1, index(within(text, "decltype"), "<") - 1) : form
        print registered(form, instantiated(text, form), name)
        return
    }
    sizes[form] = within(text, "required_threads_per_threadgroup")
    sub(/^.*kernel[^]]*\]\]/, "", text)
    reads[form] = sizes[form] != "" || text ~ /threadgroup|simdgroup|quadgroup|thread_execution_width/
    if (!templated) {
        plain[++count] = registered(form, form, name != "" ? name : "\"" form "\"")
    }
}

# --- [KERNELS] --------------------------------------------------------------------------

{ print }

/^#/ || /^[ \t]*$/ { next }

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
        print plain[at]
    }
}
