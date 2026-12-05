# Included into Dawn's CMake project by scripts/vulkan-driver.sh
# (CMAKE_PROJECT_Dawn_INCLUDE), to build libh9_tint.so in Dawn's tree,
# where Tint's targets are. It runs right after Dawn's project() call,
# before Tint's targets exist, which target_link_libraries allows.
add_subdirectory(${CMAKE_CURRENT_LIST_DIR} ${CMAKE_BINARY_DIR}/h9_tint)
