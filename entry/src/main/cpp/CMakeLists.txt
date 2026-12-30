cmake_minimum_required(VERSION 3.5.0)
project(timbrava_core)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

set(TIMBRAVA_OWN_SOURCES
    timbrava_napi.cpp
    src/dsp.cpp
    src/engine.cpp
    src/flac_decoder.cpp
    src/wav_decoder.cpp
    src/dsd_decoder.cpp
    src/flac_tag_writer.cpp
    src/mmap_file.cpp
    src/audio_output.cpp
    src/viz.cpp)

add_library(timbrava_core SHARED
            ${TIMBRAVA_OWN_SOURCES}
            third_party/xxhash.c)

target_include_directories(timbrava_core PRIVATE
                           ${NATIVERENDER_ROOT_PATH}
                           ${NATIVERENDER_ROOT_PATH}/include)
target_include_directories(timbrava_core SYSTEM PRIVATE
                           ${NATIVERENDER_ROOT_PATH}/third_party)

set_source_files_properties(${TIMBRAVA_OWN_SOURCES} PROPERTIES
                            COMPILE_OPTIONS "-Wall;-Wextra")
target_compile_options(timbrava_core PRIVATE $<$<CONFIG:Release>:-O2>)

if(CMAKE_BUILD_TYPE STREQUAL "Debug")
    target_compile_definitions(timbrava_core PRIVATE TIMBRAVA_DEBUG_TOOLS=1)
endif()

target_link_libraries(timbrava_core PUBLIC libohaudio.so libhilog_ndk.z.so libace_napi.z.so libohcrypto.so)
