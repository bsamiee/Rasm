s/\r$//
/^#/b
/\[\[function_constant\(/s/^constant_space ([^(){}=;]* \[\[[^;]*\]\];)$/inline \1/
/\[\[function_constant\(/!s/^([A-Za-z_][^(){}=;]*[^ (){}=;]) \[\[[^;]*\]\];$/static thread_local \1;/
s/template \[\[host_name\(("[^"]*"( "[^"]*")*)\)\]\] \[\[[^]]*\]\]/template __attribute__((annotate("host_name=" \1)))/g
s/\b(0x[0-9a-fA-F.]+p[+-]?[0-9]+|([0-9]+\.[0-9]*|\.[0-9]+)(e[+-]?[0-9]+)?|[0-9]+e[+-]?[0-9]+)[hH]\b/\1_H/g
s/\[\[threadgroup_space\([^)]*\)\]\]//g
s/\bthreadgroup_space\b//g
s/((static |inline |constexpr )*)auto (([A-Za-z_][A-Za-z0-9_]*::)+)(operator *(\(\)|[^ (]+)|[A-Za-z_][A-Za-z0-9_]*)\(([^()]*)\) const constant_space/template <typename> \1auto \3\5(\7) const/g
s/((static |inline |constexpr )*)auto (operator *(\(\)|[^ (]+)|[A-Za-z_][A-Za-z0-9_]*)\(([^()]*)\) const constant_space/template <typename = void> \1auto \3(\5) const/g
s/\bconstant_space\b//g
s/\.([xyzw]{2,4}|[rgba]{2,4})\b([^(]|$)/.get_\1()\2/g
s/\.get_(arg|bag|bar|barb|brag|gab|gag|garb|grab|rag)\(\)/.\1/g
s/\.get_([xyzw]{2,4}|[rgba]{2,4})\(\)( *([-+*\/%|&^]|<<|>>)?=([^=]|$))/.\1\2/g
