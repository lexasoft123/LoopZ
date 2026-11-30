add_executable(loopz-route-edit-tests route_edit_tests.cpp)
target_link_libraries(loopz-route-edit-tests PRIVATE LoopZ::Core)
loopz_test_target(loopz-route-edit-tests)
add_test(NAME loopz-route-edits COMMAND loopz-route-edit-tests)
if(LOOPZ_BUILD_MACOS_BACKEND)
  add_test(NAME loopz-distribution-signing COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/distribution_signing_tests.py")
  add_test(NAME loopz-notarize-release COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/notarize_release_tests.py")
  add_executable(loopz-installation-setup-tests installation_setup_tests.mm)
  loopz_macos_objc(loopz-installation-setup-tests)
  loopz_test_target(loopz-installation-setup-tests)
  target_link_libraries(loopz-installation-setup-tests PRIVATE loopz_desktop_setup)
  add_test(NAME loopz-installation-setup COMMAND loopz-installation-setup-tests)
  add_test(NAME loopz-driver-runtime COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/driver_runtime_tests.py")
  set_tests_properties(loopz-driver-runtime PROPERTIES TIMEOUT 30)
  add_executable(loopz-driver-host-fixture driver_host_fixture.cpp)
  loopz_test_target(loopz-driver-host-fixture)
  foreach(version IN ITEMS 1 2)
    add_library(loopz-driver-image-${version} SHARED driver_image_fixture.cpp)
    target_compile_definitions(loopz-driver-image-${version} PRIVATE LOOPZ_FIXTURE_VERSION=${version})
    loopz_test_target(loopz-driver-image-${version})
  endforeach()
  add_test(NAME loopz-broker-host COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/broker_host_tests.py")
  set_tests_properties(loopz-broker-host PROPERTIES TIMEOUT 30)
  add_test(NAME loopz-suite-transaction COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/suite_transaction_tests.py")
  set_tests_properties(loopz-suite-transaction PROPERTIES TIMEOUT 120)
  add_test(NAME loopz-suite-files COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/suite_files_tests.py")
  set_tests_properties(loopz-suite-files PROPERTIES TIMEOUT 90)
  add_test(NAME loopz-suite-update COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/suite_update_tests.py")
  set_tests_properties(loopz-suite-update PROPERTIES TIMEOUT 30)
  add_test(NAME loopz-uninstall COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/uninstall_tests.py")
  set_tests_properties(loopz-uninstall PROPERTIES TIMEOUT 30)
  add_test(NAME loopz-uninstall-journal COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/uninstall_journal_tests.py")
  set_tests_properties(loopz-uninstall-journal PROPERTIES TIMEOUT 120)
  add_test(NAME loopz-uninstall-sessions COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/uninstall_session_tests.py")
  set_tests_properties(loopz-uninstall-sessions PROPERTIES TIMEOUT 30)
  add_test(NAME loopz-uninstall-recovery COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/uninstall_recovery_tests.py")
  set_tests_properties(loopz-uninstall-recovery PROPERTIES TIMEOUT 45)
  add_test(NAME loopz-desktop-install COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/desktop_install_tests.py")
  add_test(NAME loopz-continuity-guard COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/continuity_guard_tests.py")
  add_test(NAME loopz-driver-update COMMAND /usr/bin/python3 -E -s -S
    "${PROJECT_SOURCE_DIR}/tests/driver_update_tests.py")
  add_test(NAME loopz-routing-timing-check COMMAND "${Python3_EXECUTABLE}"
    "${PROJECT_SOURCE_DIR}/tests/platform/macos/routing_timing_check_tests.py"
    "$<TARGET_FILE:loopz-engine>")
  add_executable(loopz-session-host-inspect-tests session_host_inspect_tests.mm)
  loopz_macos_objc(loopz-session-host-inspect-tests)
  loopz_test_target(loopz-session-host-inspect-tests)
  target_link_libraries(loopz-session-host-inspect-tests PRIVATE loopz_desktop_session)
  add_test(NAME loopz-session-host-inspect COMMAND loopz-session-host-inspect-tests)

  add_executable(loopz-session-tests session_tests.cpp)
  loopz_test_target(loopz-session-tests)
  target_link_libraries(loopz-session-tests PRIVATE loopz_desktop_session)
  add_test(NAME loopz-session COMMAND loopz-session-tests)
  set_tests_properties(loopz-session PROPERTIES TIMEOUT 15)
  add_executable(loopz-microphone-setup-tests microphone_setup_tests.mm)
  loopz_macos_objc(loopz-microphone-setup-tests)
  loopz_test_target(loopz-microphone-setup-tests)
  target_link_libraries(loopz-microphone-setup-tests PRIVATE loopz_desktop_permissions loopz_capture Threads::Threads)
  add_test(NAME loopz-microphone-setup COMMAND loopz-microphone-setup-tests)
  add_test(NAME loopz-consent-commands COMMAND "${Python3_EXECUTABLE}"
    "${PROJECT_SOURCE_DIR}/tests/platform/macos/consent_commands_tests.py"
    "$<TARGET_FILE:loopz-engine>")
  set_tests_properties(loopz-microphone-setup PROPERTIES TIMEOUT 15)
  add_executable(loopz-session-fixture session_fixture.cpp)
  loopz_test_target(loopz-session-fixture)
  add_executable(loopz-session-host-runner session_host_runner.mm)
  loopz_macos_objc(loopz-session-host-runner)
  loopz_test_target(loopz-session-host-runner)
  target_link_libraries(loopz-session-host-runner PRIVATE loopz_desktop_session)
  add_test(NAME loopz-session-process COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/session_process_tests.py"
    "$<TARGET_FILE:loopz-session-host-runner>" "$<TARGET_FILE:loopz-session-fixture>")
  set_tests_properties(loopz-session-process PROPERTIES TIMEOUT 90)
  add_executable(loopz-editor-initialization-tests editor_initialization_tests.mm)
  loopz_macos_objc(loopz-editor-initialization-tests)
  loopz_test_target(loopz-editor-initialization-tests)
  target_link_libraries(loopz-editor-initialization-tests PRIVATE loopz_engine_runtime Threads::Threads)
  add_test(NAME loopz-editor-initialization COMMAND loopz-editor-initialization-tests)
  add_executable(loopz-desktop-resource-tests desktop_resource_tests.mm ../../native/platform/macos/desktop/resources.mm)
  loopz_macos_objc(loopz-desktop-resource-tests)
  loopz_test_target(loopz-desktop-resource-tests)
  target_link_libraries(loopz-desktop-resource-tests PRIVATE loopz_editor_service "-framework WebKit" "-framework Security")
  add_test(NAME loopz-desktop-resources COMMAND loopz-desktop-resource-tests)
  # Explicit acceptance runner: requires a window server, private directory and
  # generated scenarios, so it is not part of the headless CTest suite.
  add_executable(loopz-webkit-engine-tests webkit_engine_tests.mm
    ../../native/platform/macos/desktop/editing_actions.mm
    ../../native/platform/macos/desktop/audio_maintenance_client.mm
    ../../native/platform/macos/desktop/bridge.mm
    ../../native/platform/macos/desktop/app_log_bridge.mm
    ../../native/platform/macos/desktop/release_updates.mm
    ../../native/platform/macos/desktop/resources.mm
    ../../native/platform/macos/desktop/login.mm
    ../../native/platform/macos/desktop/identity_account.mm)
  loopz_macos_objc(loopz-webkit-engine-tests)
  loopz_test_target(loopz-webkit-engine-tests)
  target_link_libraries(loopz-webkit-engine-tests PRIVATE loopz_app_log loopz_editor_service
    loopz_desktop_permissions loopz_desktop_setup "-framework WebKit" "-framework Security"
    "-framework UniformTypeIdentifiers" "-framework ServiceManagement" "-framework CoreServices")
  add_executable(loopz-desktop-inventory-tests desktop_inventory_tests.mm)
  loopz_macos_objc(loopz-desktop-inventory-tests)
  loopz_test_target(loopz-desktop-inventory-tests)
  target_link_libraries(loopz-desktop-inventory-tests PRIVATE loopz_device_inventory)
  add_test(NAME loopz-desktop-inventory COMMAND loopz-desktop-inventory-tests)
  add_executable(loopz-device-notification-tests device_inventory_notifications_tests.mm)
  loopz_macos_objc(loopz-device-notification-tests)
  loopz_test_target(loopz-device-notification-tests)
  target_include_directories(loopz-device-notification-tests PRIVATE
    "${PROJECT_SOURCE_DIR}/native/include"
    "${PROJECT_SOURCE_DIR}/native/platform/macos/include"
    "${PROJECT_SOURCE_DIR}/vendor/zcore/zcore/include")
  target_link_libraries(loopz-device-notification-tests PRIVATE loopz_device_settings "-framework Foundation")
  add_test(NAME loopz-device-notifications COMMAND loopz-device-notification-tests)
  add_executable(loopz-device-settings-tests device_settings_tests.mm)
  loopz_macos_objc(loopz-device-settings-tests)
  loopz_test_target(loopz-device-settings-tests)
  target_link_libraries(loopz-device-settings-tests PRIVATE loopz_device_settings)
  add_test(NAME loopz-device-settings COMMAND loopz-device-settings-tests)
  add_test(NAME loopz-desktop-signature COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/desktop_signature_tests.py" "$<TARGET_BUNDLE_DIR:loopz-desktop>")
  add_executable(loopz-editor-controller-tests editor_controller_tests.mm)
  loopz_macos_objc(loopz-editor-controller-tests)
  loopz_test_target(loopz-editor-controller-tests)
  target_link_libraries(loopz-editor-controller-tests PRIVATE loopz_editor_controller)
  add_test(NAME loopz-editor-controller COMMAND loopz-editor-controller-tests)
  add_executable(loopz-editor-protocol-tests editor_protocol_tests.mm)
  loopz_macos_objc(loopz-editor-protocol-tests)
  loopz_test_target(loopz-editor-protocol-tests)
  target_link_libraries(loopz-editor-protocol-tests PRIVATE loopz_editor_protocol)
  add_test(NAME loopz-editor-protocol COMMAND loopz-editor-protocol-tests)
  add_executable(loopz-editor-reducer-fixture editor_reducer_fixture.mm)
  loopz_macos_objc(loopz-editor-reducer-fixture)
  loopz_test_target(loopz-editor-reducer-fixture)
  target_link_libraries(loopz-editor-reducer-fixture PRIVATE loopz_editor_protocol)
  add_executable(loopz-editor-service-tests editor_service_tests.mm)
  add_executable(loopz-live-editor-client ../../native/tools/live_editor_client.mm)
  loopz_macos_objc(loopz-live-editor-client)
  target_link_libraries(loopz-live-editor-client PRIVATE loopz_editor_service)
  loopz_macos_objc(loopz-editor-service-tests)
  loopz_test_target(loopz-editor-service-tests)
  target_link_libraries(loopz-editor-service-tests PRIVATE loopz_editor_service Threads::Threads "-framework Security")
  add_test(NAME loopz-editor-service COMMAND loopz-editor-service-tests)
  set_tests_properties(loopz-editor-service PROPERTIES TIMEOUT 75)
  add_test(NAME loopz-editor-service-process COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/editor_service_process_tests.py" "$<TARGET_FILE:loopz-editor-service-tests>")
  set_tests_properties(loopz-editor-service-process PROPERTIES TIMEOUT 100)
  add_test(NAME loopz-editor-cli COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/editor_cli_tests.py" "$<TARGET_FILE:loopz-engine>")
  set_tests_properties(loopz-editor-cli PROPERTIES TIMEOUT 60)
  add_test(NAME loopz-desktop-model COMMAND "${LOOPZ_NODE_EXECUTABLE}" --test
    "${PROJECT_SOURCE_DIR}/interface/tests/model.test.mjs")
endif()
if(LOOPZ_BUILD_MACOS_BACKEND)
  add_executable(loopz-app-log-tests app_log_tests.cpp)
  loopz_test_target(loopz-app-log-tests)
  target_link_libraries(loopz-app-log-tests PRIVATE loopz_app_log)
  add_test(NAME loopz-app-log COMMAND loopz-app-log-tests)
  set_tests_properties(loopz-app-log PROPERTIES TIMEOUT 60)
  add_executable(loopz-app-log-bridge-tests app_log_bridge_tests.mm
    ../../native/platform/macos/desktop/app_log_bridge.mm)
  loopz_macos_objc(loopz-app-log-bridge-tests)
  loopz_test_target(loopz-app-log-bridge-tests)
  target_link_libraries(loopz-app-log-bridge-tests PRIVATE loopz_app_log "-framework Foundation")
  add_test(NAME loopz-app-log-bridge COMMAND loopz-app-log-bridge-tests)
  add_executable(loopz-helper-reply-tests helper_reply_tests.mm)
  loopz_macos_objc(loopz-helper-reply-tests)
  loopz_test_target(loopz-helper-reply-tests)
  target_link_libraries(loopz-helper-reply-tests PRIVATE loopz_app_log "-framework Foundation")
  add_test(NAME loopz-helper-reply COMMAND loopz-helper-reply-tests)
  add_executable(loopz-engine-log-tests engine_log_tests.cpp)
  loopz_test_target(loopz-engine-log-tests)
  add_test(NAME loopz-engine-log COMMAND loopz-engine-log-tests)
  set_tests_properties(loopz-app-log-bridge PROPERTIES TIMEOUT 60)
endif()
if(LOOPZ_BUILD_MACOS_BACKEND)
  add_executable(loopz-release-updates-tests release_updates_tests.mm
    ../../native/platform/macos/desktop/release_updates.mm)
  loopz_macos_objc(loopz-release-updates-tests)
  loopz_test_target(loopz-release-updates-tests)
  target_link_libraries(loopz-release-updates-tests PRIVATE "-framework AppKit")
  add_test(NAME loopz-release-updates COMMAND loopz-release-updates-tests)
endif()
if(LOOPZ_BUILD_MACOS_BACKEND)
  add_test(NAME loopz-audio-setup-contract COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/audio_setup_contract_tests.py" "$<TARGET_FILE:loopz-audio-setup>")
  add_executable(loopz-audio-maintenance-client-tests audio_maintenance_client_tests.mm
    ../../native/platform/macos/desktop/audio_maintenance_client.mm)
  loopz_macos_objc(loopz-audio-maintenance-client-tests)
  loopz_test_target(loopz-audio-maintenance-client-tests)
  target_link_libraries(loopz-audio-maintenance-client-tests PRIVATE loopz_app_log "-framework Foundation"
    "-framework ServiceManagement" "-framework CoreServices")
  add_test(NAME loopz-audio-maintenance-client COMMAND loopz-audio-maintenance-client-tests)
  add_test(NAME loopz-install-caveats-contract COMMAND "${Python3_EXECUTABLE}"
    "${PROJECT_SOURCE_DIR}/tests/install_caveats_contract_tests.py")
  set_tests_properties(loopz-audio-maintenance-client PROPERTIES TIMEOUT 15)
  # A test-only build of the maintenance library with journal-write fault
  # injection compiled in. The production library (linked into LoopZSetup) is
  # built without LOOPZ_IDENTITY_FAULT_INJECTION and contains no such seam.
  set(loopz_diagnostic_provenance_args)
  if(LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER)
    list(APPEND loopz_diagnostic_provenance_args --diagnostic)
  endif()
  add_test(NAME loopz-identity-binary-provenance COMMAND "${Python3_EXECUTABLE}"
    "${PROJECT_SOURCE_DIR}/scripts/identity_binary_provenance.py"
    "$<TARGET_FILE:loopz-desktop>" "$<TARGET_FILE:loopz-audio-setup>"
    ${loopz_diagnostic_provenance_args})
  add_test(NAME loopz-identity-diagnostic-collector COMMAND "${Python3_EXECUTABLE}"
    "${PROJECT_SOURCE_DIR}/tests/test_diagnose_identity_migration.py")
  if(LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER)
    add_test(NAME loopz-identity-diagnostic-safety COMMAND "${Python3_EXECUTABLE}"
      "${PROJECT_SOURCE_DIR}/tests/test_diagnose_identity_migration.py" "$<TARGET_FILE:loopz-desktop>")
  endif()
  set(loopz_maintenance_dir "${PROJECT_SOURCE_DIR}/native/platform/macos/desktop")
  add_library(loopz_audio_maintenance_faults STATIC
    "${loopz_maintenance_dir}/audio_maintenance.mm"
    "${loopz_maintenance_dir}/audio_maintenance_service.mm"
    "${loopz_maintenance_dir}/catalog_channel.cpp"
    "${loopz_maintenance_dir}/maintenance_files.mm"
    "${loopz_maintenance_dir}/maintenance_host_policy.cpp")
  loopz_macos_objc(loopz_audio_maintenance_faults)
  target_compile_definitions(loopz_audio_maintenance_faults PUBLIC LOOPZ_IDENTITY_FAULT_INJECTION=1)
  target_link_libraries(loopz_audio_maintenance_faults PUBLIC loopz_app_log loopz_desktop_session
    loopz_route_store "-framework Foundation" "-framework Security" "-framework CoreAudio")
  add_executable(loopz-audio-maintenance-tests audio_maintenance_tests.mm
    ../../native/platform/macos/desktop/identity_account.mm)
  loopz_macos_objc(loopz-audio-maintenance-tests)
  loopz_test_target(loopz-audio-maintenance-tests)
  target_link_libraries(loopz-audio-maintenance-tests PRIVATE loopz_audio_maintenance_faults "-framework ServiceManagement")
  add_test(NAME loopz-audio-maintenance COMMAND loopz-audio-maintenance-tests)
  add_test(NAME loopz-identity-migration COMMAND "${Python3_EXECUTABLE}"
    "${PROJECT_SOURCE_DIR}/tests/identity_migration_tests.py" "$<TARGET_FILE:loopz-audio-maintenance-tests>")
  set_tests_properties(loopz-identity-migration PROPERTIES ENVIRONMENT "LOOPZ_EXPECT_MIGRATION=${LOOPZ_MIGRATE_IDENTITY}")
  # Hermetic replay of the 2026-11-22 MacBook migration failure: the real helper
  # transaction against a private fake root with launchctl's exact replies,
  # failure and crash injection at every step, and relaunch recovery.
  add_test(NAME loopz-identity-macbook-replay COMMAND loopz-audio-maintenance-tests --macbook-replay)
  set_tests_properties(loopz-identity-macbook-replay PROPERTIES TIMEOUT 600)
  add_test(NAME loopz-identity-validation-discovery COMMAND loopz-audio-maintenance-tests --identity-validation-replay)
  set_tests_properties(loopz-identity-validation-discovery PROPERTIES TIMEOUT 30)
  add_test(NAME loopz-identity-catalog-reload COMMAND loopz-audio-maintenance-tests --identity-catalog-replay)
  set_tests_properties(loopz-identity-catalog-reload PROPERTIES TIMEOUT 30)
endif()

if(LOOPZ_BUILD_MACOS_BACKEND)
  add_executable(loopz-catalog-channel-tests catalog_channel_tests.cpp
    ../../native/platform/macos/desktop/catalog_channel.cpp)
  loopz_test_target(loopz-catalog-channel-tests)
  target_link_libraries(loopz-catalog-channel-tests PRIVATE Threads::Threads)
  add_test(NAME loopz-catalog-channel COMMAND loopz-catalog-channel-tests)
  add_test(NAME loopz-catalog-server COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/catalog_server_tests.py" "$<TARGET_FILE:loopz-routing-install-check>")
  set_tests_properties(loopz-catalog-channel PROPERTIES TIMEOUT 15)
  set_tests_properties(loopz-catalog-server PROPERTIES TIMEOUT 60)
endif()

if(LOOPZ_BUILD_MACOS_BACKEND)
  add_executable(loopz-identity-editor-tests identity_editor_tests.mm
    ../../native/platform/macos/desktop/identity_account.mm)
  loopz_macos_objc(loopz-identity-editor-tests)
  loopz_test_target(loopz-identity-editor-tests)
  if(LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER)
    target_compile_definitions(loopz-identity-editor-tests PRIVATE LOOPZ_IDENTITY_DIAGNOSTIC_DRIVER=1)
  endif()
  target_link_libraries(loopz-identity-editor-tests PRIVATE "-framework Foundation" "-framework ServiceManagement")
  add_test(NAME loopz-identity-editor COMMAND loopz-identity-editor-tests)
  set_tests_properties(loopz-identity-editor PROPERTIES TIMEOUT 20)
  if(LOOPZ_NODE_EXECUTABLE)
    # The interface's reachability tests drive this very fixture. With
    # LOOPZ_REQUIRE_BRIDGE_FIXTURE=1 a missing fixture fails instead of skipping,
    # so macOS CI (ctest) enforces them; Linux npm test skips them.
    # ctest builds the fixture itself (a nested build step) before the Node tests,
    # so the test is valid after a partial build and fails with a clear Node
    # message, not a skip, if the build step cannot produce it.
    add_test(NAME loopz-migration-ui-bridge-build
      COMMAND "${CMAKE_COMMAND}" --build "${CMAKE_BINARY_DIR}" --target loopz-identity-editor-tests loopz-identity-bridge-tests)
    set_tests_properties(loopz-migration-ui-bridge-build PROPERTIES
      FIXTURES_SETUP loopz-identity-editor-fixture RESOURCE_LOCK loopz-fixture-build TIMEOUT 900)
    add_test(NAME loopz-migration-ui-bridge
      COMMAND "${CMAKE_COMMAND}" -E env LOOPZ_REQUIRE_BRIDGE_FIXTURE=1
        "LOOPZ_IDENTITY_EDITOR_TESTS=$<TARGET_FILE:loopz-identity-editor-tests>"
        "${LOOPZ_NODE_EXECUTABLE}" --test "${PROJECT_SOURCE_DIR}/interface/tests/migration-bridge.test.mjs"
      WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}/interface")
    set_tests_properties(loopz-migration-ui-bridge PROPERTIES
      FIXTURES_REQUIRED loopz-identity-editor-fixture TIMEOUT 180)
    add_test(NAME loopz-migration-actions
      COMMAND "${CMAKE_COMMAND}" -E env LOOPZ_REQUIRE_BRIDGE_FIXTURE=1
        "LOOPZ_IDENTITY_BRIDGE_TESTS=$<TARGET_FILE:loopz-identity-bridge-tests>"
        "${LOOPZ_NODE_EXECUTABLE}" --test "${PROJECT_SOURCE_DIR}/interface/tests/migration-invariant.test.mjs"
      WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}/interface")
    set_tests_properties(loopz-migration-actions PROPERTIES
      FIXTURES_REQUIRED loopz-identity-editor-fixture TIMEOUT 60)

    # The migration screens run in the real WKWebView harness
    # (interface/scripts/test-webkit.mjs builds the interface bundle and the
    # fixture executable itself). Each profile is its own test so a regression
    # in any language, or in keyboard focus, fails ctest on macOS CI. A missing
    # prerequisite (interface dependencies) FAILS the setup test, never skips.
    add_test(NAME loopz-webkit-migration-prerequisites
      COMMAND "${LOOPZ_NODE_EXECUTABLE}" -e
        "const fs = require('fs'); if (!fs.existsSync('node_modules/@singz/ui')) { console.error('interface dependencies are missing: run npm ci --ignore-scripts --prefix interface'); process.exit(1); }"
      WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}/interface")
    set_tests_properties(loopz-webkit-migration-prerequisites PROPERTIES
      FIXTURES_SETUP loopz-webkit-migration-fixture TIMEOUT 30)
    foreach(profile IN ITEMS migration migration-ru migration-zh migration-focus migration-focus-ru)
      add_test(NAME loopz-webkit-${profile}
        COMMAND "${LOOPZ_NODE_EXECUTABLE}" "${PROJECT_SOURCE_DIR}/interface/scripts/test-webkit.mjs"
          "${CMAKE_BINARY_DIR}/webkit/${profile}" ${profile}
        WORKING_DIRECTORY "${PROJECT_SOURCE_DIR}")
      set_tests_properties(loopz-webkit-${profile} PROPERTIES
        FIXTURES_REQUIRED loopz-webkit-migration-fixture TIMEOUT 300)
    endforeach()
  endif()
endif()

if(LOOPZ_BUILD_MACOS_BACKEND)
  target_compile_definitions(loopz-identity-editor-tests PRIVATE
    LOOPZ_IDENTITY_EDITOR_REPLIES="${PROJECT_SOURCE_DIR}/tests/editor/fixtures/identity-editor-helper-replies.json")
  if(LOOPZ_IDENTITY_SET STREQUAL "target")
    add_test(NAME loopz-identity-editor-helper-replies COMMAND "${Python3_EXECUTABLE}"
      "${PROJECT_SOURCE_DIR}/tests/identity_editor_reply_tests.py"
      "$<TARGET_FILE:loopz-audio-maintenance-tests>"
      "${PROJECT_SOURCE_DIR}/tests/editor/fixtures/identity-editor-helper-replies.json")
  endif()
  add_test(NAME loopz-migration-consent-link COMMAND "${Python3_EXECUTABLE}"
    "${PROJECT_SOURCE_DIR}/tests/migration_consent_link_tests.py"
    "$<TARGET_FILE:loopz-desktop>" --migration-enabled "${LOOPZ_MIGRATE_IDENTITY}"
    --allow-stub "${LOOPZ_ALLOW_MIGRATION_CONSENT_STUB}")
  add_executable(loopz-login-launch-tests login_launch_tests.mm ../../native/platform/macos/desktop/login_main.mm)
  loopz_macos_objc(loopz-login-launch-tests)
  loopz_test_target(loopz-login-launch-tests)
  target_compile_definitions(loopz-login-launch-tests PRIVATE LOOPZ_LOGIN_NO_MAIN=1)
  target_link_libraries(loopz-login-launch-tests PRIVATE "-framework Foundation")
  add_test(NAME loopz-login-launch COMMAND loopz-login-launch-tests)
  add_executable(loopz-login-adapter-tests login_adapter_tests.mm
    ../../native/platform/macos/desktop/login.mm ../../native/platform/macos/desktop/identity_account.mm)
  loopz_macos_objc(loopz-login-adapter-tests)
  loopz_test_target(loopz-login-adapter-tests)
  target_include_directories(loopz-login-adapter-tests PRIVATE "${PROJECT_SOURCE_DIR}/native/platform/macos/include")
  target_link_libraries(loopz-login-adapter-tests PRIVATE loopz_app_log "-framework Foundation"
    "-framework ServiceManagement" "-framework CoreServices" "-framework AppKit")
  add_test(NAME loopz-login-adapter COMMAND loopz-login-adapter-tests)
  add_executable(loopz-identity-bridge-tests identity_bridge_tests.mm
    ../../native/platform/macos/desktop/editing_actions.mm
    ../../native/platform/macos/desktop/audio_maintenance_client.mm
    ../../native/platform/macos/desktop/bridge.mm
    ../../native/platform/macos/desktop/app_log_bridge.mm
    ../../native/platform/macos/desktop/release_updates.mm
    ../../native/platform/macos/desktop/resources.mm
    ../../native/platform/macos/desktop/login.mm
    ../../native/platform/macos/desktop/identity_account.mm)
  loopz_macos_objc(loopz-identity-bridge-tests)
  loopz_test_target(loopz-identity-bridge-tests)
  target_link_libraries(loopz-identity-bridge-tests PRIVATE loopz_app_log loopz_editor_service
    loopz_desktop_permissions loopz_desktop_setup "-framework WebKit" "-framework Security"
    "-framework UniformTypeIdentifiers" "-framework ServiceManagement" "-framework CoreServices")
  add_test(NAME loopz-identity-bridge COMMAND loopz-identity-bridge-tests)
  # Offscreen WebKit fixture injects migration state and consent; production
  # consent host construction is covered by loopz-microphone-setup-tests.
  add_executable(loopz-webkit-identity-bridge-tests webkit_identity_bridge_tests.mm
    ../../native/platform/macos/desktop/editing_actions.mm
    ../../native/platform/macos/desktop/audio_maintenance_client.mm
    ../../native/platform/macos/desktop/bridge.mm
    ../../native/platform/macos/desktop/app_log_bridge.mm
    ../../native/platform/macos/desktop/release_updates.mm
    ../../native/platform/macos/desktop/resources.mm
    ../../native/platform/macos/desktop/login.mm
    ../../native/platform/macos/desktop/identity_account.mm)
  loopz_macos_objc(loopz-webkit-identity-bridge-tests)
  loopz_test_target(loopz-webkit-identity-bridge-tests)
  target_link_libraries(loopz-webkit-identity-bridge-tests PRIVATE loopz_app_log loopz_editor_service
    loopz_desktop_permissions loopz_desktop_setup "-framework WebKit" "-framework Security"
    "-framework UniformTypeIdentifiers" "-framework ServiceManagement" "-framework CoreServices")
  add_dependencies(loopz-webkit-identity-bridge-tests loopz-interface)
  add_test(NAME loopz-webkit-identity-bridge-build
    COMMAND "${CMAKE_COMMAND}" --build "${CMAKE_BINARY_DIR}" --target loopz-webkit-identity-bridge-tests)
  set_tests_properties(loopz-webkit-identity-bridge-build PROPERTIES
    FIXTURES_SETUP loopz-webkit-identity-fixture RESOURCE_LOCK loopz-fixture-build TIMEOUT 900)
  add_test(NAME loopz-webkit-identity-bridge
    COMMAND "$<TARGET_FILE:loopz-webkit-identity-bridge-tests>" "${CMAKE_BINARY_DIR}/interface")
  set_tests_properties(loopz-webkit-identity-bridge PROPERTIES
    FIXTURES_REQUIRED loopz-webkit-identity-fixture TIMEOUT 60)

  # Production-wired end-to-end migration smoke test. The real interface bundle
  # in a real WKWebView drives the real LZBridge, identity_account.mm, login.mm
  # adapter and consent decoder; ONLY system edges are faked and each fake aborts
  # when something real is reached. No audio-maintenance client is linked, so a
  # call to the real privileged helper cannot link. docs/validation.md lists
  # what is real and what is faked. Names start with loopz-webkit-, so none of
  # them matches the release workflow's launchd exclusion
  # (-E '^loopz-(routing-service-process|session-process|editor-service-process)$').
  add_executable(loopz-webkit-migration-smoke-tests webkit_migration_smoke_tests.mm
    migration_smoke/denied_production.mm
    migration_smoke/denied_system_edges.cpp
    migration_smoke/real_microphone_setup.mm
    migration_smoke/real_installation_setup.mm
    ../../native/platform/macos/desktop/editing_actions.mm
    ../../native/platform/macos/desktop/bridge.mm
    ../../native/platform/macos/desktop/app_log_bridge.mm
    ../../native/platform/macos/desktop/release_updates.mm
    ../../native/platform/macos/desktop/resources.mm
    ../../native/platform/macos/desktop/login.mm
    ../../native/platform/macos/desktop/identity_account.mm)
  loopz_macos_objc(loopz-webkit-migration-smoke-tests)
  loopz_test_target(loopz-webkit-migration-smoke-tests)
  target_compile_definitions(loopz-webkit-migration-smoke-tests PRIVATE
    LOOPZ_SMOKE_DIRECTORY="${CMAKE_CURRENT_SOURCE_DIR}/migration_smoke"
    LOOPZ_SMOKE_COPY="${PROJECT_SOURCE_DIR}/interface/src/locales/copy.json"
    LOOPZ_IDENTITY_EDITOR_REPLIES="${PROJECT_SOURCE_DIR}/tests/editor/fixtures/identity-editor-helper-replies.json")
  # NOT loopz_desktop_permissions / loopz_desktop_setup: their sources are compiled through
  # migration_smoke/real_*.mm with the launching factories renamed, and the real
  # session_host.mm / session_process.cpp are replaced by denied_production.mm, so the
  # production launch paths do not exist in this binary (check_denied_imports.py verifies).
  target_include_directories(loopz-webkit-migration-smoke-tests PRIVATE
    "${PROJECT_SOURCE_DIR}/native/platform/macos/include")
  target_link_libraries(loopz-webkit-migration-smoke-tests PRIVATE loopz_app_log loopz_editor_service
    loopz_audio_maintenance "-framework WebKit"
    "-framework Security" "-framework UniformTypeIdentifiers" "-framework ServiceManagement"
    "-framework CoreServices")
  add_dependencies(loopz-webkit-migration-smoke-tests loopz-interface)
  add_test(NAME loopz-webkit-migration-smoke-build
    COMMAND "${CMAKE_COMMAND}" --build "${CMAKE_BINARY_DIR}" --target loopz-webkit-migration-smoke-tests)
  set_tests_properties(loopz-webkit-migration-smoke-build PROPERTIES
    FIXTURES_SETUP loopz-webkit-migration-smoke-fixture RESOURCE_LOCK loopz-fixture-build TIMEOUT 900)
  # Static proof that no launch / hardware-audio entry point can be reached from code linked
  # into the smoke binary (the dynamic proof is a mutation run, see docs/validation.md).
  add_test(NAME loopz-webkit-migration-smoke-denials
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/migration_smoke/check_denied_imports.py"
      "$<TARGET_FILE:loopz-webkit-migration-smoke-tests>"
      "${CMAKE_CURRENT_SOURCE_DIR}/migration_smoke/denied_system_edges.cpp")
  set_tests_properties(loopz-webkit-migration-smoke-denials PROPERTIES
    FIXTURES_REQUIRED loopz-webkit-migration-smoke-fixture TIMEOUT 60)
  # name;scenario[:variant][;WxH window size]. Every scenario runs in en, ru and zh so
  # the path/raw-detail and forward-control invariants hold in each language.
  foreach(smoke IN ITEMS
      "p11-wait;p11-wait"
      "p11-interrupted;p11-interrupted"
      "p10-outcomes;p10-outcomes"
      "p10-after-boot;p10-after-boot"
      "p10-shared-note;p10-shared-note"
      "p10-shared-account;p10-shared-account"
      "p9-unknown-boot;p9-unknown-boot"
      "p8-audio-restart;p8-audio-restart"
      "p8-audio-slow;p8-audio-slow"
      "p8-audio-restore;p8-audio-restore"
      "p7-legacy-remain;p7-legacy-remain"
      "p7-legacy-absent;p7-legacy-absent"
      "p7-legacy-race;p7-legacy-race"
      "p6-leftover;p6-leftover"
      "p6-activation;p6-activation"
      "p6-rollback;p6-rollback"
      "p6-relaunch-waiver;p6-relaunch-waiver"
      "happy;happy"
      "consent-failures;consent-failures"
      "denied-consent;denied-consent"
      "denied-skip;denied-skip"
      "waiver;waiver"
      "login-approval;login-approval"
      "login-keep-off;login-keep-off"
      "login-unavailable;login-unavailable"
      "retirement-pending;retirement-pending"
      "helper-approval;helper-approval"
      "controls;controls"
      "launch-read-failure;launch-read-failure"
      "helper-timeout-recover;helper-timeout-recover"
      "helper-timeout-relaunch;helper-timeout-relaunch"
      "dormant-account;dormant-account"
      "second-account;second-account"
      "pending-older-prepared;pending-older-build:prepared"
      "pending-older-requesting;pending-older-build:requesting"
      "pending-older-invalid;pending-older-build:invalid"
      "tour;tour"
      # The first-run welcome card must not cover the update screens at the 1080x650
      # minimum window or narrower: empty store, store with the tour pending, tour seen.
      "tour-defer-fresh-1080x650;tour-defer:fresh;1080x650"
      "tour-defer-pending-1080x650;tour-defer:pending;1080x650"
      "tour-defer-seen-1080x650;tour-defer:seen;1080x650"
      "tour-defer-fresh-680x860;tour-defer:fresh;680x860"
      "tour-defer-pending-680x860;tour-defer:pending;680x860"
      "tour-defer-seen-680x860;tour-defer:seen;680x860")
    list(GET smoke 0 smoke_name)
    list(GET smoke 1 smoke_scenario)
    set(smoke_size "")
    list(LENGTH smoke smoke_length)
    if(smoke_length GREATER 2)
      list(GET smoke 2 smoke_size)
    endif()
    foreach(smoke_language IN ITEMS en ru zh)
      add_test(NAME loopz-webkit-migration-smoke-${smoke_name}-${smoke_language}
        COMMAND loopz-webkit-migration-smoke-tests "${CMAKE_BINARY_DIR}/interface"
          ${smoke_scenario} ${smoke_language} ${smoke_size})
      set_tests_properties(loopz-webkit-migration-smoke-${smoke_name}-${smoke_language} PROPERTIES
        FIXTURES_REQUIRED loopz-webkit-migration-smoke-fixture TIMEOUT 180)
    endforeach()
  endforeach()
endif()
