# Cross-compiling crosvm for Android (aarch64)

Target: `aarch64-linux-android`, API level 35, dynamically linked against Bionic.

## Prerequisites

- NixOS (or Nix package manager)
- `rustup` with `aarch64-linux-android` target installed

```bash
rustup target add aarch64-linux-android
```

## Build

```bash
NIXPKGS_ALLOW_UNFREE=1 NIXPKGS_ACCEPT_ANDROID_SDK_LICENSE=1 \
  nix-shell shell.nix --run \
  'cargo build --target aarch64-linux-android --no-default-features --features gunyah,balloon,net,gpu,x,virgl_renderer --release'
```

Output binary: `target/aarch64-linux-android/release/crosvm`

## Feature Flags

Building with `--no-default-features` disables everything. You must explicitly
enable the features you need. Without a feature, its CLI flags won't exist in
the binary.

| Feature   | What it enables                        | Needed for              |
|-----------|----------------------------------------|-------------------------|
| `gunyah`  | Gunyah hypervisor backend              | Running VMs on Qualcomm |
| `balloon` | Virtio balloon device, `--no-balloon`  | Memory management       |
| `net`     | Virtio net device, `--net`, `--tap-fd` | Guest networking        |
| `qcow`    | qcow2 disk image support               | qcow2 disk images       |
| `usb`     | USB passthrough/emulation              | USB devices in guest    |
| `gpu`     | Virtio GPU                             | Graphics                |
| `audio`   | Audio device support                   | Sound in guest          |
| `slirp`   | User-mode networking (no root needed)  | Networking without TAP  |

Recommended minimum for headless Gunyah VM:

```
--features gunyah,balloon,net
```

## Deploy to device

```bash
adb push target/aarch64-linux-android/release/crosvm /data/local/tmp/crosvm
adb shell chmod 755 /data/local/tmp/crosvm
```

## What shell.nix provides

- **Android NDK r27** (27.2.12479018) via `androidenv.composeAndroidPackages`
- **Cross-compiled libcap 2.73** — the NDK sysroot only has kernel `capget`/`capset`, not the full POSIX libcap API (`cap_t`, `cap_init`, etc.) needed by crosvm
- **libprocessgroup stub** — `libprocessgroup.so` ships on Android devices but is not in the NDK; a stub satisfies the linker at build time
- **psx_load_syscalls stub** — libcap references libpsx, which is unnecessary on Android's Bionic
- **linux/securebits.h overlay** — NDK r27 kernel headers are missing `SECURE_EXEC_DENY_INTERACTIVE` and `SECURE_EXEC_RESTRICT_FILE` (added in Linux 6.11); a wrapper header using `#include_next` backfills these defines
- Correct `CC`, `CXX`, `AR`, `RANLIB`, `STRIP`, `CFLAGS`, `CXXFLAGS`, `LDFLAGS` set via `shellHook` (stdenv otherwise overrides them with the host toolchain)
- `CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS` with `-L native=` pointing to the cross-compiled libs

## Custom Patches

### Huge page reservation (`--max-4k-pages`)

Before allocating guest memory with THP, crosvm forces Android to reclaim
cached pages into zram via `/dev/memcg/{apps,system}/memory.force_empty`. This
runs synchronously before `drop_caches` and `compact_memory`, maximizing
contiguous free memory for 2MB THP allocation.

The sequence in `reserve_huge_pages()` is:
1. `memory.force_empty` on apps + system cgroups (pushes anon pages to zram)
2. `echo 3 > /proc/sys/vm/drop_caches` (frees pagecache)
3. `echo 1 > /proc/sys/vm/compact_memory` (defragments into 2MB blocks)
4. memfd + MADV_HUGEPAGE + pre-fault + mincore check

## Running on Device

```bash
# Via Termux su (KSU Next):
adb shell
run-as com.termux
export PATH=/data/data/com.termux/files/usr/bin:$PATH
export LD_LIBRARY_PATH=/data/data/com.termux/files/usr/lib
su -c "/data/local/tmp/crosvm run \
  --no-balloon \
  --lock-guest-memory \
  --max-4k-pages 0 \
  -m 8192 \
  --protected-vm \
  <other args...>"
```

## Notes

- API level 36 clang is not available in any NDK version packaged in nixpkgs — API 35 is used instead.
- The `remain` crate enforces strict alphabetical field ordering in structs. Any new fields in `cmdline.rs` or `config.rs` must respect this.
- `--max-4k-pages` only activates when `protection_type.isolates_memory()` is true (Gunyah/pKVM path).
- The mincore-based THP detection assumes 4KB host pages. On 16K page hosts, the check would need adjustment.
