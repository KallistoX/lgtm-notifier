# The notifier as one static program, in an image with nothing else in it but the usual certificate authorities and a list of the packages it is made of.
#
# Builds for the machine it runs on. Another one: `--platform linux/arm64`. The compiler itself then still runs natively.
# `--target gitea-probe` builds the image for the tests instead, see README.md.
ARG GITEA=28.5.0@sha256:619803f3608fee9d3689e7747343f09ca341230a0c32122740802609b097fa3d

# The compiler and the packages, for the program and for the tests.
FROM --platform=$BUILDPLATFORM docker.io/library/swift:6.4.4-noble@sha256:bebbd782deedca01bba833c13bc9c59fdedfe021d6ef297d257e2ea316998a64 AS packages
WORKDIR /build
COPY Package.swift Package.resolved ./
# Empty folders are enough to fetch the packages.
RUN mkdir -p Sources/LGTMCore/Resources Sources/LGTMCrypto Sources/LGTMNotifier Sources/lgtm-notifier Tests/LGTMCoreTests/Samples \
    && swift package resolve --disable-dependency-cache --force-resolved-versions

FROM docker.io/gitea/gitea:${GITEA} AS gitea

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
RUN for t in Sources/LGTMCore Sources/LGTMCrypto Sources/LGTMNotifier Tests/LGTMCoreTests; do echo > "$t/Empty.swift"; done && echo 'print()' > Sources/lgtm-notifier/main.swift \
    && swift build --build-tests --disable-automatic-resolution && tar --format=posix -cf /compiled.tar .build && rm -r /build/* .build
COPY . /repo
# So /build can be in memory.
CMD ["bash", "-euc", "cp -r /repo/. /build; tar -xf /compiled.tar; swift test --disable-automatic-resolution 2>&1 | tee /tests.out; exit ${PIPESTATUS[0]}"]

# The notifier in Rust, with its tests. It needs a network only to get ready, not to run:
# `podman build --format docker --target rust-tests -t lgtm-rust-tests -f Containerfile .` and then `podman run --rm --network none lgtm-rust-tests`
FROM docker.io/library/rust:1.100.1-alpine@sha256:1906bb6dd3d6de828a5b0707f06fb35c1f1de4e79c3bceb0193df54e7caa6d32 AS rust

FROM rust AS rust-tests
# OpenSSL gets compiled along, that takes make and perl. cargo-deny fetches its list with git.
RUN apk add --no-cache cargo-deny git make perl && rustup component add clippy rustfmt
WORKDIR /build/notifier
ENV CARGO_PROFILE_DEV_DEBUG=0
COPY notifier/Cargo.toml notifier/Cargo.lock ./
# The packages hardly ever change. Compiled with a program that does nothing, they stay in a layer of their own.
RUN mkdir src && echo 'fn main() {}' > src/main.rs && cargo test --locked --no-run && cargo clippy --locked --all-targets && rm -r src
COPY Sources/LGTMNotifier/Version.swift ../Sources/LGTMNotifier/
COPY Tests/LGTMCoreTests/Samples ../Tests/LGTMCoreTests/Samples/
COPY cases ../cases/
COPY tools/drift-check ../tools/drift-check/
# The table of messages, and which tests of the Swift notifier need a counterpart.
COPY README.md ../
COPY Tests/LGTMCoreTests/NotifierTests.swift ../Tests/LGTMCoreTests/
COPY tools/end-to-end/run.sh ../tools/end-to-end/
COPY notifier ./
RUN find src -name '*.rs' -exec touch {} +
# With what Swift has decided in /comparison, it compares as well.
CMD ["sh", "-euc", "cargo fmt --check; cargo clippy --offline --locked --all-targets; cargo test --offline --locked; cargo test --offline --locked --test cases -- --nocapture; target/debug/lgtm-notifier version; if [ -e /comparison ]; then ../tools/drift-check/compare.sh /comparison; fi"]

# The image with the notifier in Rust: `podman build --format docker --target rust-image -t lgtm-notifier-rust -f Containerfile .` The one that gets published
# is the last one in this file, and still starts the one in Swift.
FROM rust AS rust-build
RUN apk add --no-cache make perl
WORKDIR /build/notifier
COPY notifier/Cargo.toml notifier/Cargo.lock ./
RUN mkdir src && echo 'fn main() {}' > src/main.rs && cargo build --locked --release && rm -r src
COPY Sources/LGTMNotifier/Version.swift ../Sources/LGTMNotifier/
COPY tools/package-list-rust.pl ../tools/
COPY notifier ./
RUN find src -name '*.rs' -exec touch {} + && cargo build --offline --locked --release \
    && mkdir -p /image/state /image/secrets && chown 65532:65532 /image/state && cp target/release/lgtm-notifier /image/ && ln -s lgtm-notifier /image/lgtm-notifier-rust \
    && cargo tree --offline --locked --edges normal,build,no-proc-macro --prefix none --format '{p}' > /packages && perl ../tools/package-list-rust.pl < /packages > /image/packages.cdx.json

# The usual certificate authorities are part of the program. The second name is the one it has in the image with both, so whoever starts it there can take
# this image later without changing anything.
FROM scratch AS rust-image
COPY --from=rust-build /image/ /
USER 65532:65532
VOLUME /state
HEALTHCHECK --interval=1m --timeout=10s --start-period=5m --retries=2 CMD ["/lgtm-notifier", "health"]
ENTRYPOINT ["/lgtm-notifier"]

FROM packages AS build
# Has to be the same version as the compiler. The checksum is the one on swift.org.
RUN swift sdk install https://download.swift.org/swift-6.4.4-release/static-sdk/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz \
    --checksum 3360d7f1266fa76c74dd5ab91faab000486d536b3fcebea7166e36580c398e2c
ARG TARGETARCH
RUN case "$TARGETARCH" in amd64) arch=x86_64 ;; arm64) arch=aarch64 ;; *) echo "No build for $TARGETARCH" >&2; exit 1 ;; esac \
    && echo "-c release --product lgtm-notifier --swift-sdk $arch-swift-linux-musl --disable-automatic-resolution -Xlinker -s" > /options
# Encryption takes most of the time and hardly ever changes. Compiled with a program that does nothing, it stays in a layer of its own.
# In an archive, because a layer cuts the times of files to whole seconds, and then Swift compiles everything again.
RUN for t in LGTMCore LGTMCrypto LGTMNotifier; do echo > "Sources/$t/Empty.swift"; done && echo 'print()' > Sources/lgtm-notifier/main.swift \
    && swift build $(cat /options) && tar --format=posix -cf /compiled.tar .build && rm -r Sources .build
COPY Sources ./Sources
RUN tar -xf /compiled.tar && swift build $(cat /options) && mkdir /image && cp "$(swift build $(cat /options) --show-bin-path)/lgtm-notifier" /image/
RUN mkdir -p /image/etc/pki/tls/certs /image/etc/ssl/certs /image/state /image/secrets \
    && cp /etc/ssl/certs/ca-certificates.crt /image/etc/pki/tls/certs/ca-bundle.crt \
    && ln -s /state/ca-certificates.crt /image/etc/ssl/certs/ca-certificates.crt \
    && chown 65532:65532 /image/state
COPY Package.resolved tools/package-list.pl /list/
RUN perl /list/package-list.pl < /list/Package.resolved > /image/packages.cdx.json

FROM scratch
# Swift looks at /etc/ssl first. The link there leads nowhere until someone sets CA_FILE, see Certificates.swift.
COPY --from=build /image/ /
# The notifier in Rust comes along, but only starts if someone names it as the entrypoint.
COPY --from=rust-build /image/lgtm-notifier /lgtm-notifier-rust
COPY --from=rust-build /image/packages.cdx.json /packages-rust.cdx.json
USER 65532:65532
VOLUME /state
HEALTHCHECK --interval=1m --timeout=10s --start-period=5m --retries=2 CMD ["/lgtm-notifier", "health"]
ENTRYPOINT ["/lgtm-notifier"]
