# The build image of ClusterFuzzLite (.github/workflows/cflite_pr.yml): the OSS-Fuzz base builder
# (clang, libFuzzer), Nim copied from the owner's mirror of the official image (the digest is the
# pin), and what the library links. The logic is in build.py.
FROM ghcr.io/zystem/nim-upstream:2.4.2@sha256:1ea3d38e4ac7d2ec0ea304c0f8ca923cdcbe3d94953dc93ccac5e3541e28ec73 AS nim

FROM gcr.io/oss-fuzz-base/base-builder@sha256:5c9ca0aedf9137c79c36219a47904393c3a0dcfd9ac3ae0d6cefd47a69ce482b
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
