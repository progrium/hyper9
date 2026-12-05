# Built inside Dawn's CMake tree, which dawn.cmake adds this directory to
# (scripts/vulkan-driver.sh).
add_library(h9_tint SHARED h9_tint.cpp h9_xfb.cpp)
target_link_libraries(h9_tint PRIVATE
  tint_api tint_lang_spirv_reader tint_lang_wgsl_reader tint_lang_wgsl_writer tint_lang_wgsl_inspector
  tint_lang_wgsl_program tint_lang_core_ir tint_lang_core_type dawn_utils_config)
target_include_directories(h9_tint PRIVATE ${Dawn_SOURCE_DIR} ${Dawn_SOURCE_DIR}/include)
set_target_properties(h9_tint PROPERTIES CXX_VISIBILITY_PRESET hidden C_VISIBILITY_PRESET hidden)
target_compile_options(h9_tint PRIVATE -fvisibility=hidden)
set_target_properties(h9_tint PROPERTIES CXX_STANDARD 20 CXX_STANDARD_REQUIRED ON)
# Keep Tint's own symbols inside: the driver's process also loads Dawn's
# copy of Tint, without h9's patches (tint.patch), which would otherwise
# take their place.
target_link_options(h9_tint PRIVATE -Wl,--exclude-libs,ALL -Wl,-Bsymbolic)
