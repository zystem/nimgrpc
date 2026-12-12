# Static build with musl

A fully static client: no libc, OpenSSL or zlib needed on the target. For
example a binary dropped into a container image it does not control.

## Measured (2026-11-01, x86-64)

`examples/static_client.nim` does mTLS with keepalive, one gzip-compressed
unary call and one client-streaming call, through code generated from the
interop protos.

| Build | Size |
|:---|---:|
| static, musl 1.2.5, `-d:release --opt:size`, stripped | 707 KB |
| the same, packed with `upx --best --lzma` | 286 KB |
| dynamic glibc build of a minimal TLS client, stripped | ~600 KB |

The static binary has an RSS of 1.1 MiB after its calls, against 2.9 MiB for
the glibc build. The packed binary runs the same.

## Measured on x86-64 and arm64 (2026-11-28, dynamic)

CI prints the size of `examples/static_client.nim` built with `-d:release --opt:size`,
stripped (`--passL:-s`), linked to the system's glibc and zlib (not the static musl build
above; Ubuntu 24.04, Nim 2.4.0):

| CPU | Size |
|:---|---:|
| x86-64 | 699,856 bytes |
| arm64 | 724,072 bytes |

## Measured on arm64, static with musl (2026-12-11)

Built by the recipe below on a Debian 13 arm64 virtual machine (QEMU emulation without KVM on an
x86-64 host, 2 cores, 2 GB), musl 1.2.5, zlib 1.3.1, nghttp2 1.71.0, Nim 2.4.0 built from the
release source (nim-lang.org has no arm64 binary), nimgrpc 0.10.0 with bearssl_tls 0.1.3 and
nim-bearssl 0.3.1.4. `examples/static_client.nim`, `-d:release --opt:size`, stripped with
`strip`:

| Build | Size |
|:---|---:|
| static, musl 1.2.5, arm64 | 854,960 bytes |
| the same, packed with `upx --best --lzma` (upx 4.2.4) | 312,864 bytes (36.59 %) |

`file` says `ELF 64-bit LSB executable, ARM aarch64, statically linked`, and `ldd` says `not a dynamic
executable`. The client made its mTLS call (against the interop server of this repository
on x86-64, through an ssh tunnel to `127.0.0.1`), the gzip unary call and the client-streaming
call, and printed `RSS 1096 KiB` and `ok 10 300`. The packed binary (built and run on 2026-12-12 in
the same way, once) made the same calls and printed `RSS 1204 KiB` and `ok 10 300`. Not run: a
server built with musl, and the test suite on musl.

## Recipe

musl, zlib and nghttp2 are built from source once:

```sh
# musl (any mirror of git.musl-libc.org; v1.2.5 used here)
git clone --depth 1 --branch v1.2.5 https://github.com/ifduyue/musl
(cd musl && ./configure --prefix=/opt/musl --disable-shared && make -j && make install)
export CC=/opt/musl/bin/musl-gcc

# zlib
git clone --depth 1 --branch v1.3.1 https://github.com/madler/zlib
(cd zlib && ./configure --static --prefix=/opt/musl-deps && make -j && make install)

# nghttp2
tar xf nghttp2-1.71.0.tar.xz && cd nghttp2-1.71.0
cmake -S . -B build -DCMAKE_C_COMPILER=$CC -DENABLE_LIB_ONLY=ON \
  -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DCMAKE_INSTALL_PREFIX=/opt/musl-deps
cmake --build build -j && cmake --install build
```

Then the program (BearSSL is compiled from source by nim-bearssl):

```sh
nim c -d:release --opt:size -p:tests/gen \
  --cc:gcc --gcc.exe:/opt/musl/bin/musl-gcc --gcc.linkerexe:/opt/musl/bin/musl-gcc \
  --passC:-I/opt/musl-deps/include --passL:-static \
  -d:nghttp2Prefix=/opt/musl-deps \
  -d:zlibStatic -d:zlibLib=/opt/musl-deps/lib/libz.a \
  -o:client examples/static_client.nim
strip client
upx --best --lzma client      # optional
```

DNS: musl's resolver reads `/etc/resolv.conf` and `/etc/hosts` and needs no
NSS modules, so name resolution works in a bare container.
