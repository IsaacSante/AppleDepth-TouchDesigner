cmake_minimum_required(VERSION 3.14)
project(AppleDepth)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OSX_ARCHITECTURES "arm64")

# ---------------------------------------------------------------- model
# The plugin ships with the CoreML model inside its bundle. If the model
# isn't present in models/ (fresh clone), fetch it from Hugging Face
# (~50 MB, Apache 2.0). An .mlpackage is a directory of three files.
set(MODEL_NAME "DepthAnythingV2SmallF16.mlpackage")
set(MODEL_DIR "${CMAKE_CURRENT_SOURCE_DIR}/models/${MODEL_NAME}")
set(MODEL_URL "https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/main/${MODEL_NAME}")

if(NOT EXISTS "${MODEL_DIR}/Data/com.apple.CoreML/weights/weight.bin")
    message(STATUS "Downloading ${MODEL_NAME} from Hugging Face (~50 MB)...")
    foreach(MODEL_FILE
            "Manifest.json"
            "Data/com.apple.CoreML/model.mlmodel"
            "Data/com.apple.CoreML/weights/weight.bin")
        file(DOWNLOAD "${MODEL_URL}/${MODEL_FILE}" "${MODEL_DIR}/${MODEL_FILE}"
             SHOW_PROGRESS STATUS DL_STATUS)
        list(GET DL_STATUS 0 DL_CODE)
        if(NOT DL_CODE EQUAL 0)
            file(REMOVE_RECURSE "${MODEL_DIR}")
            list(GET DL_STATUS 1 DL_MSG)
            message(FATAL_ERROR "Model download failed (${MODEL_FILE}): ${DL_MSG}")
        endif()
    endforeach()
endif()

find_library(VISION_FRAMEWORK Vision REQUIRED)
find_library(COREML_FRAMEWORK CoreML REQUIRED)          # added vs. the original
find_library(COREVIDEO_FRAMEWORK CoreVideo REQUIRED)
find_library(FOUNDATION_FRAMEWORK Foundation REQUIRED)
find_library(COREFOUNDATION_FRAMEWORK CoreFoundation REQUIRED)

add_library(AppleDepth MODULE
    AppleDepth.mm
    AppleDepth.h
    TOP_CPlusPlusBase.h
    CPlusPlus_Common.h
)

# -fobjc-arc handles the Obj-C objects. CVPixelBufferRef is a CoreFoundation
# type and is NOT ARC-managed, which is why the manual CVPixelBufferRelease
# calls in runInference are correct rather than a double-free.
target_compile_options(AppleDepth PRIVATE -fobjc-arc)

target_link_libraries(AppleDepth PRIVATE
    ${VISION_FRAMEWORK}
    ${COREML_FRAMEWORK}
    ${COREVIDEO_FRAMEWORK}
    ${FOUNDATION_FRAMEWORK}
    ${COREFOUNDATION_FRAMEWORK}
)

set_target_properties(AppleDepth PROPERTIES
    BUNDLE ON
    MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist"
    MACOSX_BUNDLE_BUNDLE_NAME "AppleDepth"
    MACOSX_BUNDLE_GUI_IDENTIFIER "com.yourname.AppleDepth"
    BUNDLE_EXTENSION "plugin"
    OUTPUT_NAME "AppleDepth"
)

# Copy the model into the bundle and re-sign (adding resources after the
# linker's ad-hoc signature requires sealing the bundle again).
add_custom_command(TARGET AppleDepth POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E rm -rf
            "$<TARGET_BUNDLE_CONTENT_DIR:AppleDepth>/Resources/${MODEL_NAME}"
    COMMAND ${CMAKE_COMMAND} -E copy_directory
            "${MODEL_DIR}"
            "$<TARGET_BUNDLE_CONTENT_DIR:AppleDepth>/Resources/${MODEL_NAME}"
    COMMAND codesign --force --sign - "$<TARGET_BUNDLE_DIR:AppleDepth>"
    COMMENT "Bundling ${MODEL_NAME} into plugin Resources"
)

# `make install` drops the plugin where TouchDesigner scans for it.
install(DIRECTORY "${CMAKE_BINARY_DIR}/AppleDepth.plugin"
        DESTINATION "$ENV{HOME}/Library/Application Support/Derivative/TouchDesigner099/Plugins"
        USE_SOURCE_PERMISSIONS)
