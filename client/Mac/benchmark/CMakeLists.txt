cmake_minimum_required(VERSION 3.13)

find_library(FOUNDATION_LIBRARY Foundation REQUIRED)
find_library(METAL_LIBRARY Metal REQUIRED)

add_executable(MacRDPRenderBenchmark MacRDPRenderBenchmark.m)

target_link_libraries(MacRDPRenderBenchmark PRIVATE ${FOUNDATION_LIBRARY} ${METAL_LIBRARY})
