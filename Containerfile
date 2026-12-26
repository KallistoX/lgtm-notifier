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
USER 65532:65532
VOLUME /state
HEALTHCHECK --interval=1m --timeout=10s --start-period=5m --retries=2 CMD ["/lgtm-notifier", "health"]
ENTRYPOINT ["/lgtm-notifier"]
