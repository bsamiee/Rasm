s/\r$//
/^#/b
/;$/!{
    /\[\[[^]]*kernel[^]]*\]\]/{
        :signature
        /\)( -> void)? \{|\);/!{
            N
            b signature
        }
        /\{/!b declared
        s/(\[\[[a-z_]+\([^][]*\)), function_constant\([^][]*\)\]\]/\1]]/g
        s/(\*( const)? [A-Za-z_][A-Za-z0-9_]*) \[\[buffer\(([^][]*)\)\]\]/\1 = metal::emulation::Bound_pointer<\3>{}/g
        s/(& [A-Za-z_][A-Za-z0-9_]*) \[\[buffer\(([^][]*)\)\]\]/\1 = metal::emulation::Bound_record<\2>{}/g
        s/ \[\[buffer\(([^][]*)\)\]\]/ = metal::emulation::Bound_copy<\1>{}/g
        s/(\*( const)? [A-Za-z_][A-Za-z0-9_]*) \[\[threadgroup_space\(([^][]*)\)\]\]/\1 = metal::emulation::Bound_pointer<\3, metal::emulation::Slots::memory>{}/g
        s/(& [A-Za-z_][A-Za-z0-9_]*) \[\[threadgroup_space\(([^][]*)\)\]\]/\1 = metal::emulation::Bound_record<\2, metal::emulation::Slots::memory>{}/g
        s/ \[\[texture\(([^][]*)\)\]\]/ = metal::emulation::Bound_texture<\1>{}/g
        s/ \[\[(thread_position_in_grid|threads_per_grid|threadgroup_position_in_grid|threadgroups_per_grid|thread_position_in_threadgroup|thread_index_in_threadgroup|threads_per_threadgroup|dispatch_threads_per_threadgroup|thread_index_in_simdgroup|threads_per_simdgroup|thread_execution_width|simdgroup_index_in_threadgroup|simdgroups_per_threadgroup|dispatch_simdgroups_per_threadgroup|thread_index_in_quadgroup|quadgroup_index_in_simdgroup|quadgroup_index_in_threadgroup)\]\]/ = metal::emulation::Bound_index<metal::emulation::\1>{}/g
        s/([(,][[:space:]]*(const )?[A-Za-z_][A-Za-z0-9_:]* [A-Za-z_][A-Za-z0-9_]*)([,)])/\1 = {}\3/g
    }
}
:declared
/^ +[^()]*\[\[(texture|buffer)\([^][]*\)\]\];$/{
    s/, function_constant\([^][]*\)\]\];$/]];/
    s/ \[\[texture\(([^][]*)\)\]\];$/ = metal::emulation::Bound_texture<\1>{};/
    s/(\*( const)? [A-Za-z_][A-Za-z0-9_]*) \[\[buffer\(([^][]*)\)\]\];$/\1 = metal::emulation::Bound_pointer<\3>{};/
}
/^[A-Za-z_].*\[\[(function_constant|buffer)\([^][]*\)\]\];$/s/\bconstant_space //g
s/^([A-Za-z_][^][(){}=;]*[^][ (){}=;]) ([A-Za-z_][A-Za-z0-9_]*) \[\[(function_constant|buffer|thread_position_in_grid)(\(([^][]*)\))?\]\];$/static thread_local \1 \2{}; static const metal::emulation::Registered_variable registered_\2{metal::emulation::Unit_kind::\3, uint(\5), sizeof(\2), []() -> void* { return \&\2; }};/
s/\b(template) \[\[(kernel, )?host_name\(("[^"]*"( "[^"]*")*)\)(, kernel)?\]\]( \[\[[^]]*\]\])*/\1 __attribute__((annotate("host_name=" \3)))/g
s/\b(template) \[\[[^]]*\]\] \[\[host_name\(("[^"]*"( "[^"]*")*)\)\]\]/\1 __attribute__((annotate("host_name=" \2)))/g
s/\b(0x[0-9a-fA-F.]+p[+-]?[0-9]+|([0-9]+\.[0-9]*|\.[0-9]+)(e[+-]?[0-9]+)?|[0-9]+e[+-]?[0-9]+)[hH]\b/\1_H/g
s/\[\[threadgroup_space\([^)]*\)\]\]//g
s/^( +)threadgroup_space ([^&*()=;]+) ([A-Za-z_][A-Za-z0-9_]*)((\[[^]]*\])*);$/\1\2 (\&\3)\4 = metal::emulation::group_memory<\2\4, decltype([] {})>();/
s/\bthreadgroup_space\b//g
s/((static |inline |constexpr )*)auto (([A-Za-z_][A-Za-z0-9_]*::)+)(operator *(\(\)|[^ (]+)|[A-Za-z_][A-Za-z0-9_]*)\(([^()]*)\) const constant_space/template <typename> \1auto \3\5(\7) const/g
s/((static |inline |constexpr )*)auto (operator *(\(\)|[^ (]+)|[A-Za-z_][A-Za-z0-9_]*)\(([^()]*)\) const constant_space/template <typename = void> \1auto \3(\5) const/g
s/\b(const +constant_space|constant_space( +const)?)\b/const/g
s/\.([xyzw]{2,4}|[rgba]{2,4})\b([^(]|$)/.get_\1()\2/g
s/\.get_(arg|bag|bar|barb|brag|gab|gag|garb|grab|rag)\(\)/.\1/g
s/\.get_([xyzw]{2,4}|[rgba]{2,4})\(\)( *([-+*\/%|&^]|<<|>>)?=([^=]|$))/.\1\2/g
