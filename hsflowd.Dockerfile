# Builds hsflowd (Host sFlow) from source on top of the official FRR image,
# following the exact steps validated in hsflowd-manual-install.md. Multi-stage:
# build toolchain (gcc/clang/git/dev headers) stays out of the final image —
# only the compiled daemon, its plugin modules, and the runtime libpcap.so
# get copied in.
#
# Build:
#   docker build -f hsflowd.Dockerfile -t frr-hsflowd:10.7.1 .
#
# See hsflowd-manual-install.md for how to reference the resulting image in
# a containerlab lab.yml and bind-mount /etc/hsflowd.conf over it.

FROM quay.io/frrouting/frr:10.7.1 AS hsflowd-builder

RUN apk add --no-cache \
      git \
      build-base \
      libpcap-dev \
      linux-headers \
      clang \
      sed

RUN git clone --depth 1 https://github.com/sflow/host-sflow.git /usr/src/host-sflow

WORKDIR /usr/src/host-sflow

# Work around a real portability bug in current host-sflow master: crashFD is
# referenced unconditionally in hsflowd.c but only declared in struct _HSP
# when HAVE_BACKTRACE is set, which is never true on musl (Alpine). See
# hsflowd-manual-install.md step 3 for the full explanation.
RUN sed -i '/int crashFD;/d' src/Linux/hsflowd.h && \
    sed -i '/typedef struct _HSP {/a\    int crashFD;' src/Linux/hsflowd.h

# FEATURES="PCAP" only — see hsflowd-manual-install.md step 3 for why
# FEATURES="HOST" is the wrong choice (it's a meta-bundle pulling in eleven
# unrelated modules and their dev-library requirements).
RUN make FEATURES="PCAP" && make install


FROM quay.io/frrouting/frr:10.7.1

# Runtime-only dependency for mod_pcap.so (the -dev package is not needed
# here, only the shared library).
RUN apk add --no-cache libpcap

COPY --from=hsflowd-builder /usr/sbin/hsflowd /usr/sbin/hsflowd
COPY --from=hsflowd-builder /etc/hsflowd/modules /etc/hsflowd/modules
COPY --from=hsflowd-builder /etc/hsflowd.conf /etc/hsflowd.conf

# No ENTRYPOINT/CMD override: the base FRR image's own entrypoint is left
# untouched, and containerlab's per-node `exec:` still drives frr/hsflowd
# startup exactly as it does today. hsflowd itself is started manually per
# hsflowd-manual-install.md step 5 (or from a node's *.sh exec script, if
# you choose to add that later).
