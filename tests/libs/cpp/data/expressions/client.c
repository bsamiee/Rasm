#include <stdio.h>
#include <stdlib.h>

#include "data/expressions/program.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    static const char source[] = "1 + 2";
    expression_program* program = nullptr;
    expression_result result = {};
    const expression_status compiled = expression_program_create(source, sizeof source - 1U, nullptr, &expression_settings_language, &program, nullptr);
    const expression_status evaluated = compiled == expression_status_done ? expression_program_evaluate(program, nullptr, 0U, &result, nullptr) : compiled;
    const bool summed = evaluated == expression_status_done && result.value > 2.5 && result.value < 3.5 && result.returned == 0U;
    expression_program_destroy(program);

    return summed ? EXIT_SUCCESS : ((void)fprintf(stderr, "compiled: %u, evaluated: %u, value: %f\n", compiled, evaluated, result.value), EXIT_FAILURE);
}
