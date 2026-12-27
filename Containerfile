# The notifier as one static program, in an image with nothing else in it but a list of the packages it is made of. The usual certificate authorities are
# part of the program.
#
# Builds for the machine it runs on. Another one: `--platform linux/arm64`. The compiler is then emulated, which takes about ten times as long.
# `--target gitea-probe` builds the image for the tests instead, see README.md.
ARG GITEA=28.5.0@sha256:619803f3608fee9d3689e7747343f09ca341230a0c32122740802609b097fa3d
ARG NTFY=v2.39.0@sha256:0d9454429e6ae94723076da75068319e9ad6a9a0d1a4cf73004ba9f21a48e16d

# Swift's compiler and packages, for the tests of LGTMCore and for the person in tools/end-to-end.
FROM --platform=$BUILDPLATFORM docker.io/library/swift:6.4.4-noble@sha256:bebbd782deedca01bba833c13bc9c59fdedfe021d6ef297d257e2ea316998a64 AS packages
WORKDIR /build
COPY Package.swift Package.resolved ./
# Empty folders are enough to fetch the packages.
RUN mkdir -p Sources/LGTMCore/Resources Sources/LGTMCrypto Tests/LGTMCoreTests/Samples \
    && swift package resolve --disable-dependency-cache --force-resolved-versions

FROM docker.io/gitea/gitea:${GITEA} AS gitea
FROM docker.io/binwiederhier/ntfy:${NTFY} AS ntfy

# Swift and a real Gitea in one image. It runs without a network, so everything has to be here already.
FROM packages AS gitea-probe
# Gitea's binary needs the libraries of Alpine.
COPY --from=gitea /app/gitea/gitea /usr/local/bin/gitea
COPY --from=gitea /lib/ /musl/
RUN cp /musl/ld-musl-*.so.1 /lib/ && useradd -m probe && gitea --version && git --version && cp -r /build /home/probe/build && chown -R probe /home/probe/build
USER probe
WORKDIR /home/probe/build
CMD ["bash", "/repo/tools/gitea-probe/run.sh"]

# The tests of the package. Compiles only what is ours, and without a network: `podman build --format docker --target swift-tests -t lgtm-swift-tests
# -f Containerfile .` and then `podman run --rm --network none lgtm-swift-tests`
FROM packages AS swift-tests
# Encryption takes half of the time and hardly ever changes. Compiled with modules that are empty, it stays in a layer of its own.
# In an archive that only gets unpacked at the start, because a layer cuts the times of files to whole seconds, and then Swift compiles everything again.
RUN for t in Sources/LGTMCore Sources/LGTMCrypto Tests/LGTMCoreTests; do echo > "$t/Empty.swift"; done \
    && swift build --build-tests --disable-automatic-resolution && tar --format=posix -cf /compiled.tar .build && rm -r /build/* .build
COPY . /repo
# So /build can be in memory.
CMD ["bash", "-euc", "cp -r /repo/. /build; tar -xf /compiled.tar; swift test --disable-automatic-resolution 2>&1 | tee /tests.out; exit ${PIPESTATUS[0]}"]

# The notifier in Rust, with its tests. It needs a network only to get ready, not to run:
# `podman build --format docker --target rust-tests -t lgtm-rust-tests -f Containerfile .` and then `podman run --rm --network none lgtm-rust-tests`
FROM docker.io/library/rust:1.100.1-alpine@sha256:1906bb6dd3d6de828a5b0707f06fb35c1f1de4e79c3bceb0193df54e7caa6d32 AS rust

FROM rust AS rust-tests
# OpenSSL gets compiled along, that takes make and perl. cargo-deny fetches its list with git. Gitea needs git and bash.
RUN apk add --no-cache bash cargo-deny git make perl && rustup component add clippy rustfmt
COPY --from=gitea /app/gitea/gitea /usr/local/bin/gitea
RUN gitea --version
COPY --from=ntfy /usr/bin/ntfy /usr/local/bin/ntfy
RUN ntfy serve --help > /dev/null
ENV LGTM_GITEA=/usr/local/bin/gitea LGTM_NTFY=/usr/local/bin/ntfy
WORKDIR /build/notifier
ENV CARGO_PROFILE_DEV_DEBUG=0
COPY notifier/Cargo.toml notifier/Cargo.lock ./
# The packages hardly ever change. Compiled with a program that does nothing, they stay in a layer of their own.
RUN mkdir src && echo 'fn main() {}' > src/main.rs && cargo test --locked --no-run && cargo clippy --locked --all-targets && rm -r src
COPY Tests/LGTMCoreTests/Samples ../Tests/LGTMCoreTests/Samples/
COPY cases ../cases/
COPY tools/drift-check ../tools/drift-check/
# The table of messages.
COPY README.md ../
COPY notifier ./
RUN find src -name '*.rs' -exec touch {} +
# With what Swift has decided in /comparison, it compares as well. WITH_GITEA=1 also runs the tests that start a real Gitea.
CMD ["sh", "-euc", "cargo fmt --check; cargo clippy --offline --locked --all-targets; cargo test --offline --locked; cargo test --offline --locked --test real_ntfy -- --ignored; cargo test --offline --locked --test cases -- --nocapture; target/debug/lgtm-notifier version; if [ -e /comparison ]; then ../tools/drift-check/compare.sh /comparison; fi; if [ -n \"${WITH_GITEA:-}\" ]; then cargo test --offline --locked --test real_gitea -- --ignored --nocapture; fi"]

FROM rust AS build
RUN apk add --no-cache make perl
WORKDIR /build/notifier
COPY notifier/Cargo.toml notifier/Cargo.lock ./
RUN mkdir src && echo 'fn main() {}' > src/main.rs && cargo build --locked --release && rm -r src
COPY tools/package-list.pl ../tools/
COPY notifier ./
# The second name is the one it had in 1.0.3, beside the one in Swift. Whoever starts it there can take this image without changing anything.
RUN find src -name '*.rs' -exec touch {} + && cargo build --offline --locked --release \
    && mkdir -p /image/state /image/secrets && chown 65532:65532 /image/state && cp target/release/lgtm-notifier /image/ && ln -s lgtm-notifier /image/lgtm-notifier-rust \
    && cargo tree --offline --locked --edges normal,build,no-proc-macro --prefix none --format '{p}' > /packages && perl ../tools/package-list.pl < /packages > /image/packages.cdx.json

FROM scratch
COPY --from=build /image/ /
USER 65532:65532
VOLUME /state
HEALTHCHECK --interval=1m --timeout=10s --start-period=5m --retries=2 CMD ["/lgtm-notifier", "health"]
ENTRYPOINT ["/lgtm-notifier"]
