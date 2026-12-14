cmake_minimum_required(VERSION 3.20)
project(NppSwaggerPanel VERSION 1.1.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes).
# include/ keeps vendored snapshots so ./build.sh works standalone too.
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")
if(NOT EXISTS "${NPP_PLUGIN_INCLUDE}/NppPluginInterfaceMac.h")
    set(NPP_PLUGIN_INCLUDE "${CMAKE_SOURCE_DIR}/include")
    set(SCINTILLA_INCLUDE  "${CMAKE_SOURCE_DIR}/include")
endif()

add_library(NppSwaggerPanel SHARED src/NppSwaggerPanel.mm)
target_include_directories(NppSwaggerPanel PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE})
target_link_libraries(NppSwaggerPanel PRIVATE "-framework Cocoa" "-framework WebKit")
target_compile_options(NppSwaggerPanel PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(NppSwaggerPanel PROPERTIES PREFIX "" SUFFIX ".dylib")
target_link_options(NppSwaggerPanel PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")
target_compile_definitions(NppSwaggerPanel PRIVATE SWAGGER_PANEL_VERSION_STR="${PROJECT_VERSION}")

# Install (real plugins dir): dylib + the bundled Swagger UI resources.
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/NppSwaggerPanel")
install(TARGETS NppSwaggerPanel DESTINATION "${PLUGIN_INSTALL_DIR}")
install(DIRECTORY "${CMAKE_SOURCE_DIR}/resources/"
        DESTINATION "${PLUGIN_INSTALL_DIR}/resources"
        PATTERN ".DS_Store" EXCLUDE)
