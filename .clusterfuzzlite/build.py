"""Builds the libFuzzer targets of tools/libfuzz.nim for ClusterFuzzLite.

Run by the OSS-Fuzz `compile` step (through build.sh) in the image of .clusterfuzzlite/Dockerfile.
The environment gives CC, CFLAGS, LIB_FUZZING_ENGINE, OUT and SRC. One binary per target goes to
$OUT, with a seed corpus ($OUT/<target>_seed_corpus.zip) made by tools/fuzz.nim.
Same flags as tools/libfuzz.sh, so a finding reproduces with that script.
"""
import os
import pathlib
import subprocess
import sys
import zipfile

TARGETS = ["frames", "gzip", "everything", "legacy", "wkt", "timeout", "statusmsg",
           "h2server", "h2client", "tlsserver", "tlsclient"]


def run(args, **kw):
    print("+", " ".join(args), flush=True)
    subprocess.run(args, check=True, **kw)


def main():
    src = pathlib.Path(os.environ["SRC"]) / "nimgrpc"
    out = pathlib.Path(os.environ["OUT"])
    cc = os.environ.get("CC") or "clang"
    os.chdir(src)
    # nghttp2 and zlib with the sanitizers, so that the coverage reaches into them
    env = dict(os.environ, CLANG=cc, FUZZ_SAN=os.environ["SANITIZER"])
    run(["tools/build-nghttp2.sh"], env=dict(env, FUZZ="1"))
    run(["tools/build-zlib-fuzz.sh"], env=env)
    # ClusterFuzzLite wants a build with the one sanitizer it asks for (bad_build_check refuses an
    # ASan build that has UBSan too, and the other way round), libraries included
    sanitizer = os.environ["SANITIZER"]
    if sanitizer not in ("address", "undefined"):
        raise SystemExit(f"SANITIZER={sanitizer}: only address and undefined are supported")
    san = f"fuzzer-no-link,{sanitizer}"
    extra = [f"-d:nghttp2Prefix={src}/deps/nghttp2-fuzz",
             "-d:zlibStatic", f"-d:zlibLib={src}/deps/zlib-fuzz/lib/libz.a"]
    # the seed maker is a tool, not a target: built plain, like tools/libfuzz.sh does, with an
    # nghttp2 of its own (the environment's sanitizer flags are left out of both)
    plain = {k: v for k, v in os.environ.items()
             if k not in ("CFLAGS", "CXXFLAGS", "SANITIZER_FLAGS", "LDFLAGS")}
    run(["tools/build-nghttp2.sh"], env=plain)
    seeder = pathlib.Path("/tmp/fuzzseeds")
    run(["nim", "c", "-d:release", "--hints:off", "--nimcache:nimcache/fuzzseeds",
         f"-d:nghttp2Prefix={src}/deps/nghttp2", f"-o:{seeder}", "tools/fuzz.nim"], env=plain)
    for t in TARGETS:
        run(["nim", "c", "-d:useMalloc", "--debugger:native", "--hints:off", "--cc:clang",
             "--noMain:on", f"--clang.exe:{cc}", f"--clang.linkerexe:{cc}", f"-d:fuzzTarget={t}",
             f"--passC:-fsanitize={san} -fno-sanitize=function",
             f"--passL:-fsanitize=fuzzer,{sanitizer}",
             f"--nimcache:nimcache/cflite-{t}", *extra, f"-o:{out / t}", "tools/libfuzz.nim"])
        seeds = pathlib.Path(f"/tmp/seeds-{t}")
        seeds.mkdir(exist_ok=True)
        run([str(seeder), "seeds", t, str(seeds)])
        with zipfile.ZipFile(out / f"{t}_seed_corpus.zip", "w") as z:
            for f in sorted(seeds.iterdir()):
                z.write(f, f.name)
            # the committed corpus: the seeds and the inputs that once made a target fail
            for f in sorted((src / "fuzz" / "corpus" / t).iterdir()):
                z.write(f, "committed-" + f.name)


if __name__ == "__main__":
    sys.exit(main())
