# --- [OPERATIONS] -----------------------------------------------------------------------

function sizes_in(text) {
    return match(text, /required_threads_per_threadgroup\([^][]*\)/) ? substr(text, RSTART + 33, RLENGTH - 34) : "0"
}

function named_in(text) {
    return match(text, /host_name\([^][]*\)/) ? substr(text, RSTART + 10, RLENGTH - 11) : ""
}

function registered(call, name, sizes) {
    return "template struct metal::Registered_kernel<[] { " call "(); }, " name ", " sizes ">;"
}

function instance_in(text, tail) {
    tail = text
    sub(/^.*decltype\(/, "", tail)
    return tail != text ? substr(tail, 1, (length(tail) - 3) / 2) : declared_in(text)
}

function declared_in(text, name) {
    name = text
    sub(/^.*\]\] (void|auto) /, "", name)
    sub(/\(.*$/, "", name)
    return name
}

# --- [KERNELS] --------------------------------------------------------------------------

{ print }

/^#/ || /^[ \t]*$/ { next }

/^ *template .*\[\[[^]]*kernel[^]]*\]\].*;$/ {
    call = instance_in($0)
    form = call
    sub(/<.*$/, "", form)
    print registered(call, named_in($0), form in sizes ? sizes[form] : "0")
}

/\[\[[^]]*kernel[^]]*\]\]/ && !/;$/ {
    form = declared_in($0)
    sizes[form] = sizes_in($0)
    named = named_in($0)
    if ($0 !~ /^ *template / && previous !~ /^ *template /) {
        plain[++count] = registered(form, named != "" ? named : "\"" form "\"", sizes[form])
    }
}

{ previous = $0 }

END {
    for (index_of = 1; index_of <= count; ++index_of) {
        print plain[index_of]
    }
}
