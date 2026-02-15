{ pkgs ? import <nixpkgs> {} }:
let
  androidComposition = pkgs.androidenv.composeAndroidPackages {
    includeNDK = true;
    ndkVersions = [ "27.2.12479018" ];
    platformVersions = [ "36" ];
  };
  ndkPath = "${androidComposition.androidsdk}/libexec/android-sdk/ndk/27.2.12479018";
  toolchain = "${ndkPath}/toolchains/llvm/prebuilt/linux-x86_64";
  api = "35";

  # Meson cross-file for aarch64-linux-android (shared by libepoxy + virglrenderer)
  mesonCrossFile = pkgs.writeText "android-aarch64-cross.ini" ''
    [binaries]
    c = '${toolchain}/bin/aarch64-linux-android${api}-clang'
    cpp = '${toolchain}/bin/aarch64-linux-android${api}-clang++'
    ar = '${toolchain}/bin/llvm-ar'
    strip = '${toolchain}/bin/llvm-strip'
    pkgconfig = '${pkgs.pkg-config}/bin/pkg-config'

    [host_machine]
    system = 'android'
    cpu_family = 'aarch64'
    cpu = 'aarch64'
    endian = 'little'

    [built-in options]
    c_args = ['--sysroot=${toolchain}/sysroot', '-isystem', '${egl-pc-android}/include', '-Wno-error']
    c_link_args = ['--sysroot=${toolchain}/sysroot', '-llog']
  '';

  # Meson cross-file for gfxstream (C++ project, uses system='linux' so
  # NativeSubWindow_x11.cpp compiles; X11 is loaded dynamically at runtime).
  # Includes lib path to gpu-stubs for -lrt/-lpthread (built into Android libc).
  mesonCrossFileGfxstream = pkgs.writeText "android-aarch64-gfxstream-cross.ini" ''
    [binaries]
    c = '${toolchain}/bin/aarch64-linux-android${api}-clang'
    cpp = '${toolchain}/bin/aarch64-linux-android${api}-clang++'
    ar = '${toolchain}/bin/llvm-ar'
    strip = '${toolchain}/bin/llvm-strip'
    pkgconfig = '${pkgs.pkg-config}/bin/pkg-config'

    [host_machine]
    system = 'linux'
    cpu_family = 'aarch64'
    cpu = 'aarch64'
    endian = 'little'

    [built-in options]
    c_args = ['--sysroot=${toolchain}/sysroot', '-isystem', '${egl-pc-android}/include', '-Wno-error']
    c_link_args = ['--sysroot=${toolchain}/sysroot', '-llog', '-L${gpu-stubs-android}/lib']
    cpp_args = ['--sysroot=${toolchain}/sysroot', '-isystem', '${egl-pc-android}/include', '-Wno-error']
    cpp_link_args = ['--sysroot=${toolchain}/sysroot', '-llog', '-L${gpu-stubs-android}/lib']
  '';

  # Stub pkg-config + stub headers for Android platform APIs not in NDK.
  # Provides egl.pc (pointing to NDK sysroot) and stub log/log.h + cutils/properties.h
  # that virglrenderer's mesa utils need when DETECT_OS_ANDROID is set.
  egl-pc-android = pkgs.stdenv.mkDerivation {
    pname = "egl-pc-android-aarch64";
    version = "1.5";
    dontUnpack = true;
    installPhase = ''
      mkdir -p $out/lib/pkgconfig $out/include/log $out/include/cutils

      cat > $out/lib/pkgconfig/egl.pc <<PCEOF
      prefix=${toolchain}/sysroot/usr
      libdir=${toolchain}/sysroot/usr/lib/aarch64-linux-android/${api}
      includedir=\''${prefix}/include

      Name: egl
      Description: EGL library (Android NDK sysroot)
      Version: 1.5
      Libs: -L\''${libdir} -lEGL
      Cflags: -I\''${includedir}
      PCEOF

      # Stub log/log.h (Android platform logging, not in NDK)
      cat > $out/include/log/log.h <<'HEADER'
      #pragma once
      #include <android/log.h>
      #ifndef LOG_TAG
      #define LOG_TAG "virglrenderer"
      #endif
      #define LOG_PRI(prio, tag, ...) __android_log_print(prio, tag, __VA_ARGS__)
      HEADER

      # Stub cutils/native_handle.h (Android native buffer handle, not in NDK)
      cat > $out/include/cutils/native_handle.h <<'HEADER'
      #pragma once
      #include <stdint.h>
      typedef struct native_handle {
          int version;        /* sizeof(native_handle_t) */
          int numFds;         /* number of file descriptors at &data[0] */
          int numInts;        /* number of ints at &data[numFds] */
          int data[0];        /* numFds + numInts ints */
      } native_handle_t;
      #define native_handle_init(handle, numFds, numInts) \
          { (handle)->version = sizeof(native_handle_t); \
            (handle)->numFds = (numFds); \
            (handle)->numInts = (numInts); }
      static inline int native_handle_close(const native_handle_t* h) { return 0; }
      static inline native_handle_t* native_handle_create(int numFds, int numInts) { return 0; }
      static inline void native_handle_delete(native_handle_t* h) {}
      HEADER

      # Stub cutils/properties.h (Android property system, not in NDK)
      cat > $out/include/cutils/properties.h <<'HEADER'
      #pragma once
      #include <string.h>
      #define PROPERTY_KEY_MAX 32
      #define PROPERTY_VALUE_MAX 92
      static inline int property_get(const char *key, char *value, const char *default_value) {
        if (default_value) { strncpy(value, default_value, PROPERTY_VALUE_MAX); value[PROPERTY_VALUE_MAX - 1] = '\0'; return (int)strlen(value); }
        value[0] = '\0'; return 0;
      }
      HEADER
    '';
  };

  # Cross-compile libepoxy for aarch64-linux-android with EGL support.
  # At runtime, libepoxy dispatches EGL/GLES calls via dlopen to Android's
  # system libEGL.so (Adreno GPU) instead of Termux Mesa.
  libepoxy-android = pkgs.stdenv.mkDerivation {
    pname = "libepoxy-android-aarch64";
    version = "1.5.10";
    src = pkgs.fetchFromGitHub {
      owner = "anholt";
      repo = "libepoxy";
      rev = "1.5.10";
      sha256 = "sha256-gZiyPOW2PeTMILcPiUTqPUGRNlMM5mI1z9563v4SgEs=";
    };
    nativeBuildInputs = with pkgs; [ meson ninja pkg-config python3 ];
    dontUseMesonConfigure = true;
    postUnpack = ''
      patchShebangs source/src/gen_dispatch.py
    '';
    buildPhase = ''
      export PKG_CONFIG_PATH="${egl-pc-android}/lib/pkgconfig"
      meson setup build --cross-file=${mesonCrossFile} \
        -Dprefix=$out \
        -Degl=yes \
        -Dglx=no \
        -Dx11=false \
        -Dtests=false \
        -Ddocs=false
      ninja -C build
    '';
    installPhase = ''
      ninja -C build install
    '';
  };

  # Cross-compile virglrenderer for aarch64-linux-android with EGL (no GBM).
  # Uses our libepoxy-android for EGL dispatch, links against NDK EGL stub.
  # At runtime, Android system EGL (Adreno) is used for GL rendering.
  virglrenderer-android = pkgs.stdenv.mkDerivation {
    pname = "virglrenderer-android-aarch64";
    version = "1.2.0";
    src = /home/bluesign/src/virglrenderer;
    nativeBuildInputs = with pkgs; [ meson ninja pkg-config (python3.withPackages (ps: [ ps.pyyaml ])) ];
    dontUseMesonConfigure = true;
    postPatch = ''
      patchShebangs src
    '';
    buildPhase = ''
      export PKG_CONFIG_PATH="${libepoxy-android}/lib/pkgconfig:${egl-pc-android}/lib/pkgconfig"
      meson setup build --cross-file=${mesonCrossFile} \
        -Dprefix=$out \
        -Dplatforms=egl \
        -Dvideo=false \
        -Dtests=false \
        -Dfuzzer=false \
        -Dtracing=none \
        -Dvenus=true \
        -Dvulkan-dload=true \
        -Drender-server-worker=thread \
        -Dcheck-gl-errors=false
      ninja -C build
    '';
    installPhase = ''
      ninja -C build install
    '';
  };

  # Ashmem-based SysV SHM emulation for Android.
  # Provides shmget/shmat/shmdt/shmctl using ashmem + Unix socket fd passing,
  # compatible with termux-x11's SHM implementation.
  # LD_PRELOAD this .so so crosvm's XShmPutImage works with termux-x11.
  shmem-android = pkgs.stdenv.mkDerivation {
    pname = "shmem-android-aarch64";
    version = "1.0";
    src = ./shmem-android;
    dontUnpack = false;
    unpackPhase = "cp -r $src/* .";
    buildPhase = ''
      CC="${toolchain}/bin/aarch64-linux-android${api}-clang"
      SYSROOT="${toolchain}/sysroot"
      $CC --sysroot=$SYSROOT -shared -fPIC -o libandroid-shmem.so shmem.c \
        -DANDROID -Wno-error
    '';
    installPhase = ''
      mkdir -p $out/lib
      cp libandroid-shmem.so $out/lib/
    '';
  };

  # Cross-compile gfxstream backend for aarch64-linux-android.
  # gfxstream forwards GLES/Vulkan commands 1:1 to the host GPU, bypassing
  # virgl's GL→TGSI→GLES translation for near-native performance.
  # Uses system='android' cross-file with -DANDROID for correct EGL type handling.
  # Patches host/meson.build to add NativeSubWindow stub for android.
  # Cross-file generated at build time for source-relative X11 headers.
  gfxstream-android = pkgs.stdenv.mkDerivation {
    pname = "gfxstream-android-aarch64";
    version = "0.1.9";
    src = /home/bluesign/src/gfxstream;
    nativeBuildInputs = with pkgs; [ meson ninja pkg-config python3 ];
    dontUseMesonConfigure = true;
    postPatch = ''
      # Patch host/meson.build to add NativeSubWindow stub for android.
      # Without this, no NativeSubWindow source is compiled for system='android'
      # and linking fails with undefined references.
      sed -i "/elif host_machine.system() == 'qnx'/i\elif host_machine.system() == 'android'\n  files_lib_gfxstream_backend += files('NativeSubWindow_stub.cpp')" \
        host/meson.build

      # Fix NativeSubWindow_stub.cpp: remove #include "GlesCompat.h" which
      # conflicts with <EGL/egl.h> on Android (EGLNativeWindowType mismatch).
      # NativeSubWindow.h already conditionally includes the right header.
      sed -i '/#include "GlesCompat.h"/d' host/NativeSubWindow_stub.cpp
    '';
    buildPhase = ''
      # Generate cross-file at build time (needs source-relative X11 headers path)
      cat > gfxstream-cross.ini <<CROSSEOF
      [binaries]
      c = '${toolchain}/bin/aarch64-linux-android${api}-clang'
      cpp = '${toolchain}/bin/aarch64-linux-android${api}-clang++'
      ar = '${toolchain}/bin/llvm-ar'
      strip = '${toolchain}/bin/llvm-strip'
      pkgconfig = '${pkgs.pkg-config}/bin/pkg-config'

      [host_machine]
      system = 'android'
      cpu_family = 'aarch64'
      cpu = 'aarch64'
      endian = 'little'

      [built-in options]
      c_args = ['--sysroot=${toolchain}/sysroot', '-DANDROID', '-DVK_USE_PLATFORM_ANDROID_KHR', '-DGFXSTREAM_UNSTABLE_VULKAN_EXTERNAL_SYNC=1', '-DGFXSTREAM_UNSTABLE_VULKAN_DMABUF_WINSYS=1', '-DHAVE_MEMFD_CREATE=1', '-isystem', '${egl-pc-android}/include', '-isystem', '$(pwd)/third_party/x11/include', '-Wno-error']
      c_link_args = ['--sysroot=${toolchain}/sysroot', '-llog', '-L${gpu-stubs-android}/lib']
      cpp_args = ['--sysroot=${toolchain}/sysroot', '-DANDROID', '-DVK_USE_PLATFORM_ANDROID_KHR', '-DGFXSTREAM_UNSTABLE_VULKAN_EXTERNAL_SYNC=1', '-DGFXSTREAM_UNSTABLE_VULKAN_DMABUF_WINSYS=1', '-DHAVE_MEMFD_CREATE=1', '-isystem', '${egl-pc-android}/include', '-isystem', '$(pwd)/third_party/x11/include', '-Wno-error']
      cpp_link_args = ['--sysroot=${toolchain}/sysroot', '-llog', '-landroid', '-static-libstdc++', '-L${gpu-stubs-android}/lib']
      CROSSEOF

      export PKG_CONFIG_PATH="${egl-pc-android}/lib/pkgconfig"
      meson setup build --cross-file=gfxstream-cross.ini \
        -Dprefix=$out \
        -Dgfxstream-build=host \
        -Ddecoders=auto \
        -Ddefault_library=shared \
        -Dbuild-tests=false \
        -Dlog-level=info
      ninja -C build
    '';
    installPhase = ''
      ninja -C build install
    '';
  };

  # Stub shared libraries for display backends (wayland-client, X11, Xext)
  # and POSIX libs built into Android libc (rt, pthread).
  # These satisfy the linker at build time; at runtime on the device, crosvm
  # loads the real libraries from termux via LD_LIBRARY_PATH.
  gpu-stubs-android = pkgs.stdenv.mkDerivation {
    pname = "gpu-stubs-android-aarch64";
    version = "0.4";
    dontUnpack = true;
    nativeBuildInputs = [ pkgs.gnumake ];
    buildPhase = ''
      CC="${toolchain}/bin/aarch64-linux-android${api}-clang"
      SYSROOT="${toolchain}/sysroot"

      # --- libwayland-client stub ---
      cat > wl_stub.c <<'EOF'
      #include <stddef.h>
      #include <stdint.h>
      struct wl_display;
      struct wl_proxy;
      struct wl_message { const char *name; const char *signature; const struct wl_interface **types; };
      struct wl_interface { const char *name; int version; int method_count; const struct wl_message *methods; int event_count; const struct wl_message *events; };
      struct wl_display *wl_display_connect(const char *name) { return NULL; }
      void wl_display_disconnect(struct wl_display *display) {}
      int wl_display_get_fd(struct wl_display *display) { return -1; }
      int wl_display_dispatch(struct wl_display *display) { return -1; }
      int wl_display_dispatch_pending(struct wl_display *display) { return -1; }
      int wl_display_flush(struct wl_display *display) { return -1; }
      int wl_display_roundtrip(struct wl_display *display) { return -1; }
      int wl_display_prepare_read(struct wl_display *display) { return -1; }
      int wl_display_read_events(struct wl_display *display) { return -1; }
      void wl_display_cancel_read(struct wl_display *display) {}
      struct wl_proxy *wl_proxy_marshal_constructor(struct wl_proxy *p, uint32_t o, const struct wl_interface *i, ...) { return NULL; }
      struct wl_proxy *wl_proxy_marshal_constructor_versioned(struct wl_proxy *p, uint32_t o, const struct wl_interface *i, uint32_t v, ...) { return NULL; }
      void wl_proxy_marshal(struct wl_proxy *p, uint32_t opcode, ...) {}
      void wl_proxy_destroy(struct wl_proxy *proxy) {}
      int wl_proxy_add_listener(struct wl_proxy *proxy, void (**implementation)(void), void *data) { return -1; }
      void wl_proxy_set_user_data(struct wl_proxy *proxy, void *user_data) {}
      void *wl_proxy_get_user_data(struct wl_proxy *proxy) { return NULL; }
      uint32_t wl_proxy_get_version(struct wl_proxy *proxy) { return 0; }
      void wl_proxy_set_tag(struct wl_proxy *proxy, const char * const *tag) {}
      const char * const *wl_proxy_get_tag(struct wl_proxy *proxy) { return NULL; }
      struct wl_proxy *wl_proxy_marshal_flags(struct wl_proxy *p, uint32_t o, const struct wl_interface *i, uint32_t v, uint32_t f, ...) { return NULL; }
      uint32_t wl_proxy_get_id(struct wl_proxy *proxy) { return 0; }
      void *wl_display_get_protocol_data(struct wl_display *d) { return NULL; }
      struct wl_interface wl_display_interface;
      struct wl_interface wl_registry_interface;
      struct wl_interface wl_callback_interface;
      struct wl_interface wl_compositor_interface;
      struct wl_interface wl_shm_pool_interface;
      struct wl_interface wl_shm_interface;
      struct wl_interface wl_buffer_interface;
      struct wl_interface wl_surface_interface;
      struct wl_interface wl_seat_interface;
      struct wl_interface wl_pointer_interface;
      struct wl_interface wl_keyboard_interface;
      struct wl_interface wl_touch_interface;
      struct wl_interface wl_output_interface;
      struct wl_interface wl_region_interface;
      struct wl_interface wl_subcompositor_interface;
      struct wl_interface wl_subsurface_interface;
      struct wl_interface wl_data_device_manager_interface;
      EOF
      $CC --sysroot=$SYSROOT -shared -fPIC -o libwayland-client.so wl_stub.c -Wno-error

      # --- libX11 stub (all symbols from gpu_display/src/generated/xlib.rs) ---
      cat > x11_stub.c <<'EOF'
      #include <stddef.h>
      typedef struct _XDisplay Display;
      typedef unsigned long XID;
      typedef void *GC;
      typedef void *Visual;
      typedef void *Screen;
      typedef void *XImage;
      /* xlib.rs symbols */
      void *XAllocSizeHints(void) { return NULL; }
      unsigned long XBlackPixelOfScreen(Screen *s) { return 0; }
      int XClearWindow(Display *d, XID w) { return 0; }
      int XCloseDisplay(Display *d) { return 0; }
      int XConnectionNumber(Display *d) { return -1; }
      GC XCreateGC(Display *d, XID w, unsigned long vm, void *v) { return NULL; }
      XID XCreateSimpleWindow(Display *d, XID p, int x, int y, unsigned int w, unsigned int h, unsigned int bw, unsigned long b, unsigned long bg) { return 0; }
      int XDefaultDepthOfScreen(Screen *s) { return 24; }
      Screen *XDefaultScreenOfDisplay(Display *d) { return NULL; }
      Visual *XDefaultVisualOfScreen(Screen *s) { return NULL; }
      int XDestroyImage(XImage *img) { return 0; }
      int XDestroyWindow(Display *d, XID w) { return 0; }
      int XFlush(Display *d) { return 0; }
      int XFree(void *p) { return 0; }
      int XFreeGC(Display *d, GC gc) { return 0; }
      void *XGetVisualInfo(Display *d, long mask, void *templ, int *nitems) { return NULL; }
      XID XInternAtom(Display *d, const char *n, int o) { return 0; }
      unsigned long XKeycodeToKeysym(Display *d, unsigned int kc, int i) { return 0; }
      int XMapRaised(Display *d, XID w) { return 0; }
      int XNextEvent(Display *d, void *e) { return 0; }
      Display *XOpenDisplay(const char *name) { return NULL; }
      int XPending(Display *d) { return 0; }
      XID XRootWindowOfScreen(Screen *s) { return 0; }
      int XScreenNumberOfScreen(Screen *s) { return 0; }
      int XSelectInput(Display *d, XID w, long m) { return 0; }
      void XSetWMNormalHints(Display *d, XID w, void *h) {}
      int XSetWMProtocols(Display *d, XID w, void *a, int c) { return 0; }
      int XStoreName(Display *d, XID w, const char *n) { return 0; }
      int XSync(Display *d, int discard) { return 0; }
      typedef int (*XErrorHandler)(Display *, void *);
      XErrorHandler XSetErrorHandler(XErrorHandler handler) { return NULL; }
      XImage *XCreateImage(Display *d, Visual *v, unsigned int depth, int format, int offset, char *data, unsigned int w, unsigned int h, int bpad, int bpl) { return NULL; }
      int XPutImage(Display *d, XID draw, GC gc, XImage *img, int sx, int sy, int dx, int dy, unsigned int w, unsigned int h) { return 0; }
      int XInitThreads(void) { return 1; }
      EOF
      $CC --sysroot=$SYSROOT -shared -fPIC -o libX11.so x11_stub.c -Wno-error

      # --- libXext stub (XShm symbols from xlib.rs) ---
      cat > xext_stub.c <<'EOF'
      #include <stddef.h>
      typedef struct _XDisplay Display;
      typedef unsigned long XID;
      int XShmQueryExtension(Display *d) { return 0; }
      int XShmAttach(Display *d, void *i) { return 0; }
      int XShmDetach(Display *d, void *i) { return 0; }
      int XShmPutImage(Display *d, XID draw, void *gc, void *img, int sx, int sy, int dx, int dy, unsigned int w, unsigned int h, int se) { return 0; }
      void *XShmCreateImage(Display *d, void *v, unsigned int depth, int format, char *data, void *si, unsigned int w, unsigned int h) { return NULL; }
      int XShmGetEventBase(Display *d) { return 0; }
      EOF
      $CC --sysroot=$SYSROOT -shared -fPIC -o libXext.so xext_stub.c -Wno-error

      # --- librt and libpthread stubs (these are in Android libc, not separate) ---
      # gfxstream's Linux build uses -lrt -lpthread; on Android these are in libc.
      # Provide empty stubs so the linker is satisfied.
      cat > empty_stub.c <<'EOF'
      /* Empty: all symbols are in Android bionic libc */
      EOF
      $CC --sysroot=$SYSROOT -shared -fPIC -o librt.so empty_stub.c -Wno-error
      $CC --sysroot=$SYSROOT -shared -fPIC -o libpthread.so empty_stub.c -Wno-error

      # --- libandroid stub (ANativeWindow functions used by gfxstream EGL) ---
      # Static archive: symbols embedded in libgfxstream_backend.so, no NEEDED entry.
      # Linking the real libandroid.so would pull in libgui/libbinder which fail on device.
      cat > android_stub.c <<'EOF'
      #include <stdint.h>
      struct ANativeWindow;
      int32_t ANativeWindow_getWidth(struct ANativeWindow* window) { return 0; }
      int32_t ANativeWindow_getHeight(struct ANativeWindow* window) { return 0; }
      EOF
      $CC --sysroot=$SYSROOT -c -fPIC -o android_stub.o android_stub.c -Wno-error
      ${toolchain}/bin/llvm-ar rcs libandroid.a android_stub.o
    '';
    installPhase = ''
      mkdir -p $out/lib
      cp libwayland-client.so $out/lib/
      cp libX11.so $out/lib/
      cp libXext.so $out/lib/
      cp librt.so $out/lib/
      cp libpthread.so $out/lib/
      cp libandroid.a $out/lib/
    '';
  };

  # Cross-compile libcap for aarch64-android (the NDK sysroot only has
  # the kernel capability header, not the full POSIX libcap API).
  libcap-android = pkgs.stdenv.mkDerivation {
    pname = "libcap-android-aarch64";
    version = "2.73";
    src = pkgs.fetchurl {
      url = "https://kernel.org/pub/linux/libs/security/linux-privs/libcap2/libcap-2.73.tar.xz";
      sha256 = "sha256-ZAX2CJz0zdjCcVQM2ZBlTXjdCxmJstm9og+TOnWnlaU=";
    };
    nativeBuildInputs = with pkgs; [ gnumake gcc perl ];
    dontConfigure = true;
    buildPhase = ''
      cd libcap

      # Generate cap_names.h using the HOST compiler (can't run aarch64 binaries).
      # Use host kernel headers for capability defines (stable across versions).
      make cap_names.h BUILD_CC=gcc CC=gcc

      # Provide a stub for psx_load_syscalls (from libpsx, not needed on Android).
      cat > psx_stub.c <<'EOF'
      void psx_load_syscalls(long (**syscall_fn)(), long (**syscall6_fn)()) {}
      EOF

      # Provide a stub for libprocessgroup (ships on device, not in NDK).
      cat > processgroup_stub.c <<'EOF'
      #include <stdbool.h>
      #include <sys/types.h>
      bool android_set_process_profiles(uid_t uid, pid_t pid, size_t num_profiles, const char** profiles) { return true; }
      EOF

      # Cross-compile libcap for aarch64-android
      ${toolchain}/bin/aarch64-linux-android${api}-clang \
        --sysroot=${toolchain}/sysroot \
        -c -O2 -fPIC \
        -I. -Iinclude -Iinclude/uapi \
        cap_alloc.c cap_proc.c cap_extint.c cap_flag.c cap_text.c cap_file.c psx_stub.c
      ${toolchain}/bin/llvm-ar rcs libcap.a *.o

      # Build stub libprocessgroup
      ${toolchain}/bin/aarch64-linux-android${api}-clang \
        --sysroot=${toolchain}/sysroot \
        -c -O2 -fPIC processgroup_stub.c
      ${toolchain}/bin/llvm-ar rcs libprocessgroup.a processgroup_stub.o
    '';
    installPhase = ''
      mkdir -p $out/lib $out/include/sys $out/include/linux
      cp libcap.a $out/lib/
      cp libprocessgroup.a $out/lib/
      cp include/sys/capability.h $out/include/sys/
      cp include/sys/securebits.h $out/include/sys/ 2>/dev/null || true

      # Provide a supplementary linux/securebits.h that adds the newer
      # secure-bit defines missing from NDK r27's kernel headers (Linux 6.11+).
      cat > $out/include/linux/securebits.h <<'HEADER'
#include_next <linux/securebits.h>

/* Backfill defines added in Linux 6.11 (not yet in NDK r27). */
#ifndef SECURE_EXEC_DENY_INTERACTIVE
#define SECURE_EXEC_DENY_INTERACTIVE    8
#define SECBIT_EXEC_DENY_INTERACTIVE    (issecure_mask(SECURE_EXEC_DENY_INTERACTIVE))
#define SECBIT_EXEC_DENY_INTERACTIVE_LOCKED (issecure_mask(SECURE_EXEC_DENY_INTERACTIVE + 1))
#endif

#ifndef SECURE_EXEC_RESTRICT_FILE
#define SECURE_EXEC_RESTRICT_FILE       10
#define SECBIT_EXEC_RESTRICT_FILE       (issecure_mask(SECURE_EXEC_RESTRICT_FILE))
#define SECBIT_EXEC_RESTRICT_FILE_LOCKED (issecure_mask(SECURE_EXEC_RESTRICT_FILE + 1))
#endif

/* Override SECURE_ALL_BITS to include the new bits. */
#ifdef SECURE_ALL_BITS
#undef SECURE_ALL_BITS
#endif
#define SECURE_ALL_BITS (issecure_mask(SECURE_NOROOT) | \
    issecure_mask(SECURE_NO_SETUID_FIXUP) | \
    issecure_mask(SECURE_KEEP_CAPS) | \
    issecure_mask(SECURE_NO_CAP_AMBIENT_RAISE) | \
    issecure_mask(SECURE_EXEC_DENY_INTERACTIVE) | \
    issecure_mask(SECURE_EXEC_RESTRICT_FILE))

#ifdef SECURE_ALL_LOCKS
#undef SECURE_ALL_LOCKS
#endif
#define SECURE_ALL_LOCKS (SECURE_ALL_BITS << 1)
HEADER
    '';
  };

  # Cross-compile Android display client static library for crosvm.
  # Implements the C FFI functions expected by gpu_display_android.rs,
  # using abstract Unix domain socket IPC + shared memory.
  android-display-client = pkgs.stdenv.mkDerivation {
    pname = "android-display-client-aarch64";
    version = "1.0";
    src = ./android-display-client;
    dontUnpack = false;
    unpackPhase = "cp -r $src/* .";
    buildPhase = ''
      CC="${toolchain}/bin/aarch64-linux-android${api}-clang"
      SYSROOT="${toolchain}/sysroot"
      $CC --sysroot=$SYSROOT -c display_client.c -o display_client.o \
        -DANDROID -fPIC -O2 -Wall
      ${toolchain}/bin/llvm-ar rcs libcrosvm_android_display_client.a display_client.o
    '';
    installPhase = ''
      mkdir -p $out/lib
      cp libcrosvm_android_display_client.a $out/lib/
    '';
  };
in
pkgs.mkShell {
  buildInputs = with pkgs; [
    androidComposition.androidsdk
    rustup
    python3
    gnumake
    pkg-config
    llvmPackages.libclang  # for bindgen
    protobuf               # protoc compiler
    coreutils
    wayland-scanner        # wayland-scanner (host tool)
    wayland.dev            # wayland-client headers
    wayland-protocols      # protocol XML files
    meson                  # for building libepoxy/virglrenderer
    ninja                  # meson backend
  ];

  ANDROID_NDK_HOME = ndkPath;
  LIBCLANG_PATH = "${pkgs.llvmPackages.libclang.lib}/lib";

  # Cargo linker/ar for cross target
  CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER = "${toolchain}/bin/aarch64-linux-android${api}-clang";
  CARGO_TARGET_AARCH64_LINUX_ANDROID_AR = "${toolchain}/bin/llvm-ar";

  # cc crate target-specific vars
  CC_aarch64_linux_android = "${toolchain}/bin/aarch64-linux-android${api}-clang";
  CXX_aarch64_linux_android = "${toolchain}/bin/aarch64-linux-android${api}-clang++";
  AR_aarch64_linux_android = "${toolchain}/bin/llvm-ar";
  RANLIB_aarch64_linux_android = "${toolchain}/bin/llvm-ranlib";

  CROSS_COMPILE = "";
  MINIJAIL_BINDGEN_TARGET = "aarch64-linux-android";
  BINDGEN_EXTRA_CLANG_ARGS = "--sysroot=${toolchain}/sysroot --target=aarch64-linux-android${api} -isystem ${libcap-android}/include -isystem ${pkgs.wayland.dev}/include";
  PKG_CONFIG_ALLOW_CROSS = "1";

  # Use shellHook to override CC/CXX/AR/etc after stdenv setup,
  # which otherwise replaces them with the host toolchain.
  shellHook = ''
    export CC="${toolchain}/bin/aarch64-linux-android${api}-clang"
    export CXX="${toolchain}/bin/aarch64-linux-android${api}-clang++"
    export AR="${toolchain}/bin/llvm-ar"
    export RANLIB="${toolchain}/bin/llvm-ranlib"
    export STRIP="${toolchain}/bin/llvm-strip"
    export CFLAGS="--sysroot=${toolchain}/sysroot -isystem ${libcap-android}/include -isystem ${pkgs.wayland.dev}/include -Wno-error"
    export CXXFLAGS="--sysroot=${toolchain}/sysroot -isystem ${libcap-android}/include -isystem ${pkgs.wayland.dev}/include -Wno-error"
    export LDFLAGS="-L${libcap-android}/lib -L${gpu-stubs-android}/lib -L${virglrenderer-android}/lib -L${libepoxy-android}/lib -L${gfxstream-android}/lib -L${android-display-client}/lib"
    export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="-L native=${libcap-android}/lib -L native=${gpu-stubs-android}/lib -L native=${virglrenderer-android}/lib -L native=${libepoxy-android}/lib -L native=${gfxstream-android}/lib -L native=${android-display-client}/lib -l dylib=c++ -l dylib=aaudio"
    export PKG_CONFIG_PATH="${virglrenderer-android}/lib/pkgconfig:${libepoxy-android}/lib/pkgconfig:${gfxstream-android}/lib/pkgconfig:''${PKG_CONFIG_PATH:-}"
    export PKG_CONFIG_PATH_x86_64_unknown_linux_gnu="${virglrenderer-android}/lib/pkgconfig:${libepoxy-android}/lib/pkgconfig:${gfxstream-android}/lib/pkgconfig:''${PKG_CONFIG_PATH_x86_64_unknown_linux_gnu:-}"
    # gfxstream: env var override bypasses pkg-config probing in rutabaga_gfx build.rs
    export GFXSTREAM_PATH="${gfxstream-android}/lib"

    echo "=== Android Native EGL Build Environment ==="
    echo "libepoxy-android: ${libepoxy-android}"
    echo "virglrenderer-android: ${virglrenderer-android}"
    echo "gfxstream-android: ${gfxstream-android}"
    echo "gpu-stubs (X11/wayland/rt/pthread): ${gpu-stubs-android}"
    echo "shmem-android (ashmem shim): ${shmem-android}"
    echo "android-display-client: ${android-display-client}"
    echo ""
    echo "Build (virgl only): cargo build --release --target aarch64-linux-android \\"
    echo "  --features 'gpu,x,virgl_renderer,net,balloon,gunyah' \\"
    echo "  --no-default-features -p crosvm"
    echo ""
    echo "Build (virgl + gfxstream): cargo build --release --target aarch64-linux-android \\"
    echo "  --features 'gpu,x,virgl_renderer,gfxstream,net,balloon,gunyah' \\"
    echo "  --no-default-features -p crosvm"
    echo ""
    echo "Build (android display): cargo build --release --target aarch64-linux-android \\"
    echo "  --features 'gpu,android_display,virgl_renderer,gfxstream,net,balloon,gunyah' \\"
    echo "  --no-default-features -p crosvm"
    echo ""
    echo "Deploy:"
    echo "  adb push target/aarch64-linux-android/release/crosvm /data/local/tmp/"
    echo "  adb push ${virglrenderer-android}/lib/libvirglrenderer.so /data/local/tmp/"
    echo "  adb push ${libepoxy-android}/lib/libepoxy.so.0 /data/local/tmp/"
    echo "  adb push ${gfxstream-android}/lib/libgfxstream_backend.so /data/local/tmp/"
  '';
}
