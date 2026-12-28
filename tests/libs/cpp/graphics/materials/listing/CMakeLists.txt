project(rasm-materials-listing-tests LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/libs/cpp/graphics/shading/listing/listing.cmake")

# --- [OPERATIONS] -----------------------------------------------------------------------

function(document_test name presets want)
    set(folder "${CMAKE_CURRENT_BINARY_DIR}/${name}")
    configure_file(../baking/specimen.h "${folder}/specimen.h" COPYONLY)
    file(CONFIGURE OUTPUT "${folder}/specimen.json" CONTENT "{\"specimen_ground\": ${presets}}\n" @ONLY)
    add_test(
        NAME "${PROJECT_NAME}::${name}"
        COMMAND "${script_shell}" "${listing_script}" /dev/stdout "${CMAKE_SOURCE_DIR}/libs/cpp" "${folder}" graphics/shading
    )
    set_tests_properties("${PROJECT_NAME}::${name}" PROPERTIES PASS_REGULAR_EXPRESSION "${want}" TIMEOUT 20)
endfunction()

# --- [TESTS] ----------------------------------------------------------------------------

document_test(
    a_preset_holds_what_its_bases_state_and_its_own_changes
    [[{"wet": {"base": "iron", "state": 0.75}, "iron": {"base": "ore", "pitch": 0.25}, "ore": {"pitch": 0.5, "relief": 0.125, "state": 0.5}}]]
    [["name":"wet","title":"Wet","values":{"pitch":\[0\.25\],"relief":\[0\.125\],"state":\[0\.75\]},"bases":{"":"iron"}]]
)
document_test(an_unknown_field_is_refused [[{"iron": {"hue": 1}}]] "specimen_ground\\.iron\\.hue is no field of specimen_ground")
document_test(a_value_past_its_limit_is_refused [[{"iron": {"state": 2}}]] "specimen_ground\\.iron\\.state is 2, outside 0 to 1")
document_test(text_in_place_of_a_number_is_refused [[{"iron": {"state": "wet"}}]] "specimen_ground\\.iron\\.state is \"wet\", no number")
document_test(a_color_of_two_numbers_is_refused [[{"iron": {"color": [1, 1]}}]] "specimen_ground\\.iron\\.color needs 3 numbers")
document_test(an_unknown_base_is_refused [[{"iron": {"base": "rust", "state": 0.1}}]] "specimen_ground\\.iron stands on rust, no preset of specimen_ground")
document_test(a_preset_standing_on_itself_is_refused [[{"iron": {"base": "ore"}, "ore": {"base": "iron"}}]] "stands on itself")
document_test(a_color_takes_the_name_of_a_measured_one [[{"iron": {"color": "color_construction_concrete"}}]] [["name":"iron","title":"Iron","values":{"color":\[0]])
