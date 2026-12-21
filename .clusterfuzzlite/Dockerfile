# The build image of ClusterFuzzLite (.github/workflows/cflite_pr.yml): the OSS-Fuzz base builder
# (clang, libFuzzer), Nim copied from the owner's mirror of the official image (the digest is the
# pin), and what the library links. The logic is in build.py.
FROM ghcr.io/zystem/nim-upstream:2.4.0@sha256:90010b41fe07ef09c9f489062cf04e5b7cbbeeafb03d90058588deab46f2798c AS nim

FROM gcr.io/oss-fuzz-base/base-builder@sha256:3559aac7afdd97af6a2084276b32c537d47c39e0afafb55e9daeef58c8004020
COPY --from=nim /opt/nim /opt/nim
ENV PATH=/opt/nim/bin:$PATH

# every step runs one program with its arguments (exec form, no shell)
RUN ["apt-get", "update"]
RUN ["apt-get", "install", "-y", "--no-install-recommends", "cmake", "zlib1g-dev", "xz-utils", "git", "ca-certificates"]

# the nimble dependencies (the pins are in nimgrpc.nimble)
WORKDIR $SRC/deps
COPY nimgrpc.nimble nimgrpc.nimble
RUN ["nimble", "install", "-y", "--depsOnly"]

COPY . $SRC/nimgrpc
COPY .clusterfuzzlite/build.sh .clusterfuzzlite/build.py $SRC/
WORKDIR $SRC/nimgrpc
