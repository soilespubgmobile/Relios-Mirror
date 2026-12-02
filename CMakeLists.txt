# Relios Mirror: the iPad's AirPlay screen mirroring in a window of its own (no OBS).
#
#   ReliosMirror(.exe)             the window: decodes (FFmpeg), shows and plays (SDL2), records; wired (USB)
#                                  mirroring on Windows (viewer/usbqt.c, viewer/qtproto.c)
#   relios-airplay-receiver(.exe)    ReliosOBS's receiver (receiver/; what Relios Mirror changed is marked): the network side
#
# Windows: built in MSYS2's UCRT64 (see paketle.sh, derle.bat and .github/workflows/windows.yml).
cmake_minimum_required(VERSION 3.20)
project(ReliosMirror C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_EXTENSIONS ON)
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/bin)

if(WIN32)
  set(OPENSSL_USE_STATIC_LIBS TRUE) # the receiver is one .exe without DLLs
  # Exploit mitigations for every program (the linker already turns on ASLR and DEP; paketle.sh checks both):
  # stack canaries, and the checked forms of the C library's memory and string functions.
  add_compile_options(-fstack-protector-strong)
  add_link_options(-fstack-protector-strong)
  add_compile_definitions(_FORTIFY_SOURCE=2)
endif()
if(APPLE)
  set(OPENSSL_USE_STATIC_LIBS TRUE) # (the receiver needs no OpenSSL from Homebrew at run time)
endif()
add_subdirectory(receiver)

find_package(PkgConfig REQUIRED)
pkg_check_modules(FFMPEG REQUIRED IMPORTED_TARGET libavformat libavcodec libswscale libavutil)
pkg_check_modules(SDL2TTF REQUIRED IMPORTED_TARGET SDL2_ttf)
if(NOT APPLE)
  find_package(SDL2 REQUIRED CONFIG)
endif()

if(WIN32)
  enable_language(RC)
  add_executable(ReliosMirror WIN32 viewer/main.c viewer/proc_win.c viewer/proc.h viewer/version.h viewer/app.rc
                 viewer/qtproto.c viewer/qtproto.h viewer/usbqt.c viewer/usbqt.h viewer/usbqueue.c viewer/usbqueue.h)
  set_source_files_properties(viewer/app.rc PROPERTIES COMPILE_FLAGS "-I${CMAKE_CURRENT_SOURCE_DIR}/viewer")
  # (cfgmgr32, setupapi: the device list and the USB driver for wired mirroring; cfgmgr32 first, so that the CM_
  # functions come from the DLL that documents them)
  target_link_libraries(ReliosMirror PRIVATE bcrypt advapi32 shell32 user32 ole32 cfgmgr32 setupapi)
  # the one-file version: carries the whole folder and unpacks it at the first start (see paketle.sh)
  add_executable(launcher WIN32 viewer/launcher.c viewer/app.rc)
  target_link_options(launcher PRIVATE -static)
  # the USB driver's installer, run with administrator rights: static, and only Windows' own DLLs (cfgmgr32 and
  # bcrypt are not linked: the CM_ functions come from setupapi, bcrypt is loaded from System32; paketle.sh checks)
  add_executable(relios-usb-kurucu WIN32 viewer/usbdriver.c viewer/usbids.h viewer/usbqt.h viewer/usbdriver.rc)
  set_source_files_properties(viewer/usbdriver.rc PROPERTIES COMPILE_FLAGS "-I${CMAKE_CURRENT_SOURCE_DIR}/viewer")
  target_link_libraries(relios-usb-kurucu PRIVATE setupapi advapi32 shell32)
  target_link_options(relios-usb-kurucu PRIVATE -static)
  target_compile_options(relios-usb-kurucu PRIVATE -Wall -Wextra)
  # it also installs the virtual camera, and accepts its DLL only with the fingerprint of the one this build made
  # (paketle.sh passes it: -DSOFTCAM_SHA256=...). Without it the camera cannot be installed.
  if(SOFTCAM_SHA256 MATCHES "^[0-9a-f]+$")
    string(LENGTH "${SOFTCAM_SHA256}" softcam_sha_len)
    if(softcam_sha_len EQUAL 64)
      target_compile_definitions(relios-usb-kurucu PRIVATE SOFTCAM_SHA256="${SOFTCAM_SHA256}")
    endif()
  endif()
else()
  add_executable(ReliosMirror viewer/main.c viewer/proc_posix.c viewer/proc.h viewer/qtproto.c viewer/qtproto.h
                 viewer/usbqt.c viewer/usbqt.h viewer/usbqueue.c viewer/usbqueue.h)
  target_link_libraries(ReliosMirror PRIVATE m)
endif()
target_include_directories(ReliosMirror PRIVATE receiver)
if(APPLE)
  # macOS: SDL2, SDL2_ttf (with FreeType) and FFmpeg (with x264) are linked in, as paketle-mac.sh builds them: one
  # program file that needs nothing but macOS itself. Their pkg-config "static" flags, with "-framework X" pairs
  # made into single linker flags (the pair would otherwise reach the linker as a library called X)
  function(relios_link_flags out)
    set(result)
    set(framework FALSE)
    foreach(f IN LISTS ARGN)
      if(framework)
        list(APPEND result "-Wl,-framework,${f}")
        set(framework FALSE)
      elseif(f STREQUAL "-framework")
        set(framework TRUE)
      else()
        list(APPEND result "${f}")
      endif()
    endforeach()
    set(${out} ${result} PARENT_SCOPE)
  endfunction()
  relios_link_flags(ttf_link ${SDL2TTF_STATIC_LDFLAGS})
  relios_link_flags(ffmpeg_link ${FFMPEG_STATIC_LDFLAGS})
  target_include_directories(ReliosMirror PRIVATE ${SDL2TTF_STATIC_INCLUDE_DIRS} ${FFMPEG_STATIC_INCLUDE_DIRS})
  target_compile_options(ReliosMirror PRIVATE ${SDL2TTF_STATIC_CFLAGS_OTHER} ${FFMPEG_STATIC_CFLAGS_OTHER})
  target_link_libraries(ReliosMirror PRIVATE ${ttf_link} ${ffmpeg_link})
else()
  if(TARGET SDL2::SDL2main)
    target_link_libraries(ReliosMirror PRIVATE SDL2::SDL2main)
  endif()
  target_link_libraries(ReliosMirror PRIVATE PkgConfig::SDL2TTF SDL2::SDL2 PkgConfig::FFMPEG)
endif()
# (FFmpeg's and SDL's headers differ a little between versions: a pointer's "const" is not an error here)
target_compile_options(ReliosMirror PRIVATE -Wall -Wno-error=incompatible-pointer-types -Wno-deprecated-declarations)
