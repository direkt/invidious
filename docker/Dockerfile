# https://github.com/openssl/openssl/releases/tag/openssl-4.1.1
ARG OPENSSL_VERSION='4.1.1'
ARG OPENSSL_SHA256='cb6a1080edd2f71fd0cf785d57df479fe67998aa166151f407cb50e50db8fc62'

FROM 84codes/crystal:1.22.3-alpine AS dependabot-crystal

# We compile openssl ourselves due to a memory leak in how crystal interacts
# with openssl
# Reference: https://github.com/iv-org/invidious/issues/1438#issuecomment-3087636228
#
# This stage starts from plain Alpine, not from the Crystal image: the Crystal
# tag is rebuilt almost daily, which would invalidate the cached OpenSSL build.
# Keep it on the Alpine release that the Crystal image is based on.
FROM alpine:3.25 AS openssl-builder
RUN apk add --no-cache build-base curl perl linux-headers

WORKDIR /

ARG OPENSSL_VERSION
ARG OPENSSL_SHA256
RUN curl -Ls "https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz" --output openssl-${OPENSSL_VERSION}.tar.gz
RUN echo "${OPENSSL_SHA256}  openssl-${OPENSSL_VERSION}.tar.gz" | sha256sum -c
RUN tar -xzf openssl-${OPENSSL_VERSION}.tar.gz

# Invidious links statically, so only the static libraries are needed.
RUN cd openssl-${OPENSSL_VERSION} && \
    ./Configure --openssldir=/etc/ssl no-apps no-docs no-shared no-tests && \
    make -j$(nproc) build_libs

# Only what the final link needs, so that CI can cache a few megabytes instead
# of the whole build tree.
FROM scratch AS openssl
ARG OPENSSL_VERSION
COPY --from=openssl-builder /openssl-${OPENSSL_VERSION}/include /openssl-${OPENSSL_VERSION}/include
COPY --from=openssl-builder /openssl-${OPENSSL_VERSION}/*.a /openssl-${OPENSSL_VERSION}/*.pc /openssl-${OPENSSL_VERSION}/

# Git metadata and player dependencies are prepared in their own stages, so that
# commits and CSS/JS edits don't invalidate the compile step below.
FROM dependabot-crystal AS build-info
WORKDIR /invidious
COPY ./.git/ ./.git/
RUN { \
        echo "branch=$(git branch | sed -n '/* /s///p')"; \
        echo "commit=$(git rev-list HEAD --max-count=1 --abbrev-commit)"; \
        echo "version=$(git log -1 --format=%ci | awk '{print $1}' | sed s/-/./g)"; \
        echo "tag=$(git tag --points-at HEAD | head -n 1)"; \
    } > /build_info.txt && grep -q '^commit=.' /build_info.txt

FROM dependabot-crystal AS player-dependencies
WORKDIR /invidious
COPY ./scripts/fetch-player-dependencies.cr ./scripts/
COPY ./videojs-dependencies.yml ./videojs-dependencies.yml
RUN mkdir -p assets/videojs && crystal run ./scripts/fetch-player-dependencies.cr
COPY ./scripts/fetch-sabr-dependencies.cr ./scripts/
# Pinned versions of the SABR npm bundles, checked at build time
COPY ./package.json ./package.json
COPY ./assets/js/sabr/ ./assets/js/sabr/
RUN crystal run ./scripts/fetch-sabr-dependencies.cr

FROM dependabot-crystal AS builder

RUN apk add --no-cache sqlite-static yaml-static

WORKDIR /invidious
COPY ./shard.yml ./shard.yml
COPY ./shard.lock ./shard.lock
RUN shards install --frozen --skip-executables

COPY ./src/ ./src/
COPY ./spec/ ./spec/
COPY ./config/config.example.yml ./config/config.example.yml
COPY ./locales/ ./locales/
# Before a local Docker build, run git submodule update --init mocks.
COPY ./mocks/ ./mocks/

RUN --mount=type=cache,target=/root/.cache/crystal crystal spec -v --warnings all \
    --link-flags "-lxml2 -llzma"

# The specs link the system OpenSSL dynamically. Only the static application
# build below uses the separately compiled OpenSSL.
RUN apk del openssl-dev openssl-libs-static

ARG release
ARG OPENSSL_VERSION
COPY --from=openssl /openssl-${OPENSSL_VERSION} /openssl-${OPENSSL_VERSION}

RUN --mount=type=cache,target=/root/.cache/crystal if [[ "${release}" == 1 ]] ; then \
        PKG_CONFIG_PATH=/openssl-${OPENSSL_VERSION} \
        crystal build ./src/invidious.cr \
        --release \
        -Dskip_videojs_download -Dexternal_build_info \
        --static --warnings all \
        --link-flags "-lxml2 -llzma"; \
    else \
        PKG_CONFIG_PATH=/openssl-${OPENSSL_VERSION} \
        crystal build ./src/invidious.cr \
        -Dskip_videojs_download -Dexternal_build_info \
        --static --warnings all \
        --link-flags "-lxml2 -llzma"; \
    fi

FROM alpine:3.24
RUN apk add --no-cache rsvg-convert ttf-opensans tini tzdata words-en
WORKDIR /invidious
RUN addgroup -g 1000 -S invidious && \
    adduser -u 1000 -S invidious -G invidious
COPY --chown=invidious ./config/config.* ./config/
RUN mv -n config/config.example.yml config/config.yml
RUN sed -i 's/host: \(127.0.0.1\|localhost\)/host: invidious-db/' config/config.yml
COPY ./config/sql/ ./config/sql/
COPY ./locales/ ./locales/
COPY --from=builder /invidious/invidious .
COPY ./assets/ ./assets/
COPY --from=player-dependencies /invidious/assets/videojs/ ./assets/videojs/
COPY --from=player-dependencies /invidious/assets/js/sabr/ ./assets/js/sabr/
COPY --from=build-info /build_info.txt ./build_info.txt
RUN chmod o+rX -R ./assets ./config ./locales

EXPOSE 3000
USER invidious
ENTRYPOINT ["/sbin/tini", "--"]
CMD [ "/invidious/invidious" ]
