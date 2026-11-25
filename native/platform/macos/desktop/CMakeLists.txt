find_program(LOOPZ_NODE_EXECUTABLE node REQUIRED)
file(GLOB_RECURSE LOOPZ_INTERFACE_SOURCES CONFIGURE_DEPENDS
  "${PROJECT_SOURCE_DIR}/interface/src/*.jsx"
  "${PROJECT_SOURCE_DIR}/interface/src/*.js"
  "${PROJECT_SOURCE_DIR}/interface/src/*.css"
  "${PROJECT_SOURCE_DIR}/interface/src/*.json")
set(LOOPZ_INTERFACE_OUTPUT "${PROJECT_BINARY_DIR}/interface")
add_custom_command(
  OUTPUT "${LOOPZ_INTERFACE_OUTPUT}/index.html" "${LOOPZ_INTERFACE_OUTPUT}/loopz.js" "${LOOPZ_INTERFACE_OUTPUT}/loopz.css"
  COMMAND "${LOOPZ_NODE_EXECUTABLE}" scripts/build.mjs "${LOOPZ_INTERFACE_OUTPUT}"
  WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}/interface"
  DEPENDS ${LOOPZ_INTERFACE_SOURCES} "${PROJECT_SOURCE_DIR}/branding/mark.js" "${PROJECT_SOURCE_DIR}/interface/scripts/build.mjs"
          "${PROJECT_SOURCE_DIR}/interface/package-lock.json" "${PROJECT_SOURCE_DIR}/interface/packages/singz-ui-1.9.5.tgz"
  VERBATIM)
add_custom_target(loopz-interface DEPENDS "${LOOPZ_INTERFACE_OUTPUT}/index.html" "${LOOPZ_INTERFACE_OUTPUT}/loopz.js" "${LOOPZ_INTERFACE_OUTPUT}/loopz.css")
# Portable application log: ring, per-launch file, retention and file tailing.
add_library(loopz_app_log STATIC app_log.cpp)
loopz_strict_target(loopz_app_log)
target_include_directories(loopz_app_log PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
find_package(Threads REQUIRED)
target_link_libraries(loopz_app_log PUBLIC Threads::Threads)
add_library(loopz_desktop_session STATIC session.cpp session_host.mm session_process.cpp)
loopz_macos_objc(loopz_desktop_session)
target_link_libraries(loopz_desktop_session PUBLIC loopz_app_log "-framework Foundation" "-framework Security")
add_library(loopz_desktop_permissions STATIC microphone_setup.mm)
loopz_macos_objc(loopz_desktop_permissions)
target_include_directories(loopz_desktop_permissions PUBLIC "${PROJECT_SOURCE_DIR}/native/platform/macos/include")
target_link_libraries(loopz_desktop_permissions PUBLIC loopz_desktop_session)
add_library(loopz_desktop_setup STATIC installation_setup.mm)
loopz_macos_objc(loopz_desktop_setup)
target_link_libraries(loopz_desktop_setup PUBLIC loopz_app_log "-framework Foundation" "-framework Security")
add_executable(loopz-login login_main.mm)
loopz_macos_objc(loopz-login)
target_link_libraries(loopz-login PRIVATE loopz_desktop_session)
set_target_properties(loopz-login PROPERTIES OUTPUT_NAME "LoopZLogin")
add_executable(loopz-desktop MACOSX_BUNDLE
  main.mm
  window_visibility.mm
  bridge.mm
  resources.mm
  login.mm
  identity_account.mm
  diagnostics.mm
  app_log_bridge.mm
  release_updates.mm
  audio_maintenance_client.mm)
target_sources(loopz-desktop PRIVATE editing_actions.mm)
loopz_macos_objc(loopz-desktop)
if(LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER)
  target_sources(loopz-desktop PRIVATE identity_driver.mm)
  target_compile_definitions(loopz-desktop PRIVATE LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER=1)
endif()
target_link_libraries(loopz-desktop PRIVATE loopz_app_log loopz_editor_service loopz_desktop_permissions loopz_desktop_setup "-framework WebKit" "-framework Security" "-framework UniformTypeIdentifiers" "-framework ServiceManagement" "-framework CoreServices")
set_target_properties(loopz-desktop PROPERTIES OUTPUT_NAME "LoopZ"
  MACOSX_BUNDLE_INFO_PLIST "${PROJECT_BINARY_DIR}/packaging/desktop.plist")
add_dependencies(loopz-desktop loopz-interface loopz-login)
set_property(TARGET loopz-desktop APPEND PROPERTY LINK_DEPENDS
  "${LOOPZ_INTERFACE_OUTPUT}/index.html" "${LOOPZ_INTERFACE_OUTPUT}/loopz.js" "${LOOPZ_INTERFACE_OUTPUT}/loopz.css"
  "${PROJECT_SOURCE_DIR}/branding/icon.icns"
  "$<TARGET_FILE:loopz-login>" "${PROJECT_BINARY_DIR}/packaging/login-agent.plist")
add_custom_command(TARGET loopz-desktop POST_BUILD
  COMMAND "${CMAKE_COMMAND}" -E make_directory "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/LaunchAgents"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "$<TARGET_FILE:loopz-login>" "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/MacOS/LoopZLogin"
  COMMAND /usr/bin/codesign --force --sign - --identifier ${LOOPZ_ID_BUNDLES_LOGIN_ITEM} --timestamp=none "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/MacOS/LoopZLogin"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${PROJECT_BINARY_DIR}/packaging/login-agent.plist" "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/LaunchAgents/${LOOPZ_ID_LAUNCHD_PLISTS_LOGIN}"
  COMMAND "${CMAKE_COMMAND}" -E make_directory "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Resources/interface"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
    "${LOOPZ_INTERFACE_OUTPUT}/index.html" "${LOOPZ_INTERFACE_OUTPUT}/loopz.js" "${LOOPZ_INTERFACE_OUTPUT}/loopz.css"
    "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Resources/interface"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different
    "${PROJECT_SOURCE_DIR}/branding/icon.icns"
    "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Resources/LoopZ.icns"
  COMMAND /usr/bin/codesign --force --sign - --timestamp=none "$<TARGET_BUNDLE_DIR:loopz-desktop>"
  VERBATIM)

if("${LOOPZ_ID_BUNDLES_EDITOR}" STREQUAL "${LOOPZ_ID_TARGET_BUNDLES_EDITOR}")
  # Lookup/unregistration handles only: migration never registers these aliases.
  # Keeping their frozen names in the sealed bundle lets SMAppService address
  # old BTM items while the target registrations are approved and verified.
  set_property(TARGET loopz-desktop APPEND PROPERTY LINK_DEPENDS
    "${PROJECT_BINARY_DIR}/packaging/legacy-login-agent.plist"
    "${PROJECT_BINARY_DIR}/packaging/legacy-audio-maintenance.plist")
  add_custom_command(TARGET loopz-desktop POST_BUILD
    COMMAND "${CMAKE_COMMAND}" -E make_directory "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/LaunchDaemons"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${PROJECT_BINARY_DIR}/packaging/legacy-login-agent.plist" "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/LaunchAgents/${LOOPZ_ID_LEGACY_LOGIN_PLIST}"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${PROJECT_BINARY_DIR}/packaging/legacy-audio-maintenance.plist" "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/LaunchDaemons/${LOOPZ_ID_LEGACY_SETUP_PLIST}"
    COMMAND /usr/bin/codesign --force --sign - --timestamp=none "$<TARGET_BUNDLE_DIR:loopz-desktop>"
    VERBATIM)
endif()

# Managed privileged maintenance service; the packager supplies its sealed payload.
add_library(loopz_audio_maintenance STATIC audio_maintenance.mm audio_maintenance_service.mm catalog_channel.cpp maintenance_files.mm maintenance_host_policy.cpp)
loopz_macos_objc(loopz_audio_maintenance)
target_link_libraries(loopz_audio_maintenance PUBLIC loopz_app_log loopz_desktop_session loopz_route_store
  "-framework Foundation" "-framework Security" "-framework CoreAudio")
add_executable(loopz-audio-setup audio_setup_main.mm)
loopz_macos_objc(loopz-audio-setup)
set_target_properties(loopz-audio-setup PROPERTIES OUTPUT_NAME "LoopZSetup")
target_link_libraries(loopz-audio-setup PRIVATE loopz_audio_maintenance)

add_dependencies(loopz-desktop loopz-audio-setup)
set_property(TARGET loopz-desktop APPEND PROPERTY LINK_DEPENDS
  "$<TARGET_FILE:loopz-audio-setup>" "${PROJECT_BINARY_DIR}/packaging/audio-maintenance.plist")
add_custom_command(TARGET loopz-desktop POST_BUILD
  COMMAND "${CMAKE_COMMAND}" -E make_directory "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/Helpers"
  COMMAND "${CMAKE_COMMAND}" -E make_directory "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/LaunchDaemons"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "$<TARGET_FILE:loopz-audio-setup>" "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/Helpers/LoopZSetup"
  COMMAND /usr/bin/codesign --force --sign - --identifier ${LOOPZ_ID_BUNDLES_SETUP_HELPER} --timestamp=none "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/Helpers/LoopZSetup"
  COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${PROJECT_BINARY_DIR}/packaging/audio-maintenance.plist" "$<TARGET_BUNDLE_DIR:loopz-desktop>/Contents/Library/LaunchDaemons/${LOOPZ_ID_LAUNCHD_PLISTS_SETUP}"
  COMMAND /usr/bin/codesign --force --sign - --timestamp=none "$<TARGET_BUNDLE_DIR:loopz-desktop>"
  VERBATIM)
