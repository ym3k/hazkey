set(PROTO_FILES
    ${CMAKE_CURRENT_SOURCE_DIR}/../../protocol/base.proto
    ${CMAKE_CURRENT_SOURCE_DIR}/../../protocol/commands.proto
    ${CMAKE_CURRENT_SOURCE_DIR}/../../protocol/config.proto
)

add_library(fcitx5-hazkey SHARED hazkey_state.cpp hazkey_engine.cpp hazkey_candidate.cpp hazkey_preedit.cpp hazkey_server_connector.cpp)

if(Protobuf_VERSION VERSION_GREATER_EQUAL "3.15")
    # 3.15 ~：stable proto3 optional support
    message(STATUS "Using standard protobuf_generate (protobuf ${Protobuf_VERSION})")
    protobuf_generate(
        TARGET fcitx5-hazkey
        LANGUAGE cpp
        PROTOS ${PROTO_FILES}
        IMPORT_DIRS ${CMAKE_CURRENT_SOURCE_DIR}/../../protocol
        PROTOC_OUT_DIR ${CMAKE_CURRENT_BINARY_DIR}
    )
elseif(Protobuf_VERSION VERSION_GREATER_EQUAL "3.12")
    # 3.12 ~ 3.14: build with flag. cannot use PROTOC_OPTIONS.
    # Ubuntu 22.04: v3.12.4 (2025/8/28)
    message(STATUS "Using manual protoc execution for proto3 optional (protobuf ${Protobuf_VERSION})")

    set(PROTO_SRCS)
    set(PROTO_HDRS)

    foreach(PROTO_FILE ${PROTO_FILES})
        get_filename_component(PROTO_NAME ${PROTO_FILE} NAME_WE)
        get_filename_component(PROTO_PATH ${PROTO_FILE} ABSOLUTE)
        set(PROTO_SRC "${CMAKE_CURRENT_BINARY_DIR}/${PROTO_NAME}.pb.cc")
        set(PROTO_HDR "${CMAKE_CURRENT_BINARY_DIR}/${PROTO_NAME}.pb.h")

        list(APPEND PROTO_SRCS ${PROTO_SRC})
        list(APPEND PROTO_HDRS ${PROTO_HDR})

        add_custom_command(
            OUTPUT ${PROTO_SRC} ${PROTO_HDR}
            COMMAND ${Protobuf_PROTOC_EXECUTABLE}
            ARGS --cpp_out=${CMAKE_CURRENT_BINARY_DIR}
                 --experimental_allow_proto3_optional
                 --proto_path=${CMAKE_CURRENT_SOURCE_DIR}/../../protocol
                 ${CMAKE_CURRENT_SOURCE_DIR}/../../protocol/${PROTO_NAME}.proto
            DEPENDS ${PROTO_FILE}
            COMMENT "Generating C++ protobuf files from ${PROTO_FILE}"
            VERBATIM
        )
    endforeach()

    target_sources(fcitx5-hazkey PRIVATE ${PROTO_SRCS} ${PROTO_HDRS})
else()
    # ~ 3.12：no proto3 optional support
    message(FATAL_ERROR "protobuf 3.12+ required for proto3 optional support. Current version: ${Protobuf_VERSION}")
endif()

configure_file(hazkey_constants.h.in hazkey_constants.h @ONLY)

target_include_directories(fcitx5-hazkey PRIVATE ${CMAKE_CURRENT_BINARY_DIR} ${Protobuf_INCLUDE_DIRS})
target_link_libraries(fcitx5-hazkey PRIVATE Fcitx5::Core Fcitx5::Config ${Protobuf_LITE_LIBRARIES})


set_target_properties(fcitx5-hazkey PROPERTIES PREFIX "")
install(TARGETS fcitx5-hazkey DESTINATION "${FCITX_INSTALL_LIBDIR}/fcitx5")

configure_file(hazkey-addon.conf.in.in hazkey-addon.conf.in @ONLY)
fcitx5_translate_desktop_file("${CMAKE_CURRENT_BINARY_DIR}/hazkey-addon.conf.in" "hazkey-addon.conf")
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/hazkey-addon.conf" RENAME hazkey.conf DESTINATION "${FCITX_INSTALL_PKGDATADIR}/addon")

# Unlike hazkey-addon.conf.in.in above, this file is a single .in (not
# .in.in), so it needs its own configure_file() pass to substitute
# @HAZKEY_ICON_NAME@ before fcitx5_translate_desktop_file() (which only
# merges gettext translations, not CMake @VAR@ substitution). Without this,
# the installed hazkey.conf's Icon= line was left as the literal string
# "@HAZKEY_ICON_NAME@", so the input-method selector/menu couldn't resolve
# an icon for Hazkey (only the addon's own icon, substituted correctly via
# the two-stage path above, ever worked).
configure_file(hazkey-im.conf.in hazkey-im-configured.conf.in @ONLY)
fcitx5_translate_desktop_file("${CMAKE_CURRENT_BINARY_DIR}/hazkey-im-configured.conf.in" "hazkey-im.conf")
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/hazkey-im.conf" RENAME hazkey.conf DESTINATION "${FCITX_INSTALL_PKGDATADIR}/inputmethod")

# mode indicator icons (Japanese / Direct Input status), used via
# InputMethodEngineV2::subModeIconImpl. Installed as raster PNGs under the
# same "apps" context/sizes as the main hazkey icon (see
# hazkey-server/CMakeLists.txt), since not every tray implementation (e.g.
# quickshell's SystemTray) resolves scalable SVG icons from a "status"
# context. The scalable SVGs are kept too for icon-theme-aware consumers.
set(HAZKEY_MODE_ICON_BASENAMES hazkey-mode-hiragana hazkey-mode-direct)
foreach(_mode_icon ${HAZKEY_MODE_ICON_BASENAMES})
    install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/../icons/${_mode_icon}.svg
            DESTINATION ${CMAKE_INSTALL_FULL_DATADIR}/icons/hicolor/scalable/status)
    foreach(_size 24 32 48 256)
        install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/../icons/${_mode_icon}_${_size}x${_size}.png
                RENAME ${_mode_icon}.png
                DESTINATION ${CMAKE_INSTALL_FULL_DATADIR}/icons/hicolor/${_size}x${_size}/apps)
    endforeach()
endforeach()
