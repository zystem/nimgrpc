# The image of the short fuzz run of a pull request (.github/workflows/fuzz-pr.yml): clang 18 and
# python3 from Ubuntu 24.04, Nim from the owner's mirror of the official image (the digest is the
# pin), and what tools/build-nghttp2.sh and tools/build-zlib-fuzz.sh need. tools/fuzz.py fetches
# the nimble packages itself, before the fuzzing starts. Every step runs one program (exec form).
FROM ghcr.io/zystem/nim-upstream:2.4.4@sha256:b1a122dab489df93c0d16aaf3875933f756f8241e3e4932296d7727b26b0a127 AS nim

FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09
COPY --from=nim /opt/nim /opt/nim
ENV PATH=/opt/nim/bin:$PATH
RUN ["apt-get", "update"]
RUN ["apt-get", "install", "-y", "--no-install-recommends", "clang-18", "libclang-rt-18-dev", "lld-18", "cmake", "make", "zlib1g-dev", "xz-utils", "git", "curl", "ca-certificates", "python3", "build-essential"]
