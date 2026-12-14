# syntax=docker/dockerfile:1.9
ARG PG_MAJOR=17
FROM cgr.dev/chainguard/wolfi-base:latest AS base

# Use the same PostgreSQL packages when compiling and running the extensions.
RUN apk upgrade --no-cache

# Wolfi does not package these extensions for PostgreSQL 17, so they are compiled from checked upstream archives.
FROM base AS build-base
ARG PG_MAJOR
RUN apk add --no-cache build-base curl flex bison perl pax-utils "postgresql-${PG_MAJOR}-dev"
ENV PATH=/usr/libexec/postgresql${PG_MAJOR}:$PATH
# usage: fetch <name> <url> <sha256>; unpacks into /tmp/<name>
COPY --chmod=755 <<'EOF' /usr/local/bin/fetch
#!/bin/sh
set -euo pipefail
curl --fail --location --retry 3 "$2" -o "/tmp/$1.tar.gz"
echo "$3  /tmp/$1.tar.gz" | sha256sum -c -
mkdir "/tmp/$1"
tar -xzf "/tmp/$1.tar.gz" -C "/tmp/$1" --strip-components=1
EOF
# usage: runtime-packages; lists the packages that provide the libraries /extension links against.
# The runtime stage installs these exact packages, so it gets the same library versions the build used.
COPY --chmod=755 <<'EOF' /usr/local/bin/runtime-packages
#!/bin/sh
set -euo pipefail
scanelf --needed --nobanner --format '%n#p' --recursive /extension | tr ',' '\n' | grep -v '^$' | sort -u |
while read -r so; do
	lib=$(find /usr/lib /lib -maxdepth 1 -name "$so" | head -n 1)
	[ -n "$lib" ] || { echo "no file for $so" >&2; exit 1; }
	apk info -q --who-owns "$lib" | grep -v '^$' || { echo "no package owns $lib" >&2; exit 1; }
done | sed -E 's/-[0-9][^-]*-r[0-9]+$//' | sort -u
EOF

# Extension versions match Amazon RDS for PostgreSQL 17.9-R2, so local behaviour matches production.
# Check https://docs.aws.amazon.com/AmazonRDS/latest/PostgreSQLReleaseNotes/postgresql-extensions.html before changing them.
FROM build-base AS ext-builder
ARG PG_MAJOR
ARG PG_PARTMAN_VERSION=5.2.4
ARG PG_PARTMAN_SHA256=462464d83389ef20256b982960646a1572341c0beb09eeff32b4a69f04e31b76
ARG PG_CRON_VERSION=1.6.7
ARG PG_CRON_SHA256=d950bc29155f31017567e23a31d268ff672e98276c0e9d062512fb7870351f03
ARG PGVECTOR_VERSION=0.8.1
ARG PGVECTOR_SHA256=a9094dfb85ccdde3cbb295f1086d4c71a20db1d26bf1d6c39f07a7d164033eb4
ARG PG_HINT_PLAN_VERSION=1.7.1
ARG PG_HINT_PLAN_SHA256=abda8930527e152832e2cbd2813212973db55c81df3d6313593dafc74335d4df

# OPTFLAGS='' stops pgvector compiling for the build machine's CPU (-march=native)
RUN set -eux; \
    fetch pg_partman "https://codeload.github.com/pgpartman/pg_partman/tar.gz/refs/tags/v${PG_PARTMAN_VERSION}" "$PG_PARTMAN_SHA256"; \
    fetch pg_cron "https://codeload.github.com/citusdata/pg_cron/tar.gz/refs/tags/v${PG_CRON_VERSION}" "$PG_CRON_SHA256"; \
    fetch pgvector "https://codeload.github.com/pgvector/pgvector/tar.gz/refs/tags/v${PGVECTOR_VERSION}" "$PGVECTOR_SHA256"; \
    fetch pg_hint_plan "https://codeload.github.com/ossc-db/pg_hint_plan/tar.gz/refs/tags/REL${PG_MAJOR}_$(echo "$PG_HINT_PLAN_VERSION" | tr . _)" "$PG_HINT_PLAN_SHA256"; \
    for ext in pg_partman pg_cron pgvector pg_hint_plan; do \
        make -C "/tmp/$ext" -j"$(nproc)" with_llvm=no OPTFLAGS=''; \
        make -C "/tmp/$ext" install with_llvm=no OPTFLAGS='' DESTDIR=/extension; \
        mkdir -p "/extension/usr/share/licenses/$ext"; \
        find "/tmp/$ext" -maxdepth 1 \( -name 'LICENSE*' -o -name 'COPYRIGHT*' \) -exec cp {} "/extension/usr/share/licenses/$ext/" \; ; \
    done; \
    runtime-packages > /runtime-packages

FROM build-base AS postgis-builder
ARG POSTGIS_VERSION=3.5.6
ARG POSTGIS_SHA256=4f3e51f14c19ba5408c87ef2339eac8f3fa1cc297573dae574d9908d6d597766

# Includes every PostGIS extension RDS offers: raster (GDAL), topology, tiger geocoder and address standardizer.
# RDS does not offer postgis_sfcgal.
RUN set -eux; \
    apk add --no-cache geos-dev proj-dev gdal-dev json-c-dev protobuf-c-dev libxml2-dev gmp-dev pcre2-dev; \
    fetch postgis "https://download.osgeo.org/postgis/source/postgis-${POSTGIS_VERSION}.tar.gz" "$POSTGIS_SHA256"; \
    cd /tmp/postgis; \
    ./configure --without-sfcgal; \
    make -j"$(nproc)" with_llvm=no; \
    make install with_llvm=no DESTDIR=/extension; \
    mkdir -p /extension/usr/share/licenses/postgis; \
    cp LICENSE.TXT COPYING /extension/usr/share/licenses/postgis/; \
    runtime-packages > /runtime-packages

FROM build-base AS pgrouting-builder
ARG PGROUTING_VERSION=3.6.3
ARG PGROUTING_SHA256=d14b424534be8f69cfd1fdc8cb41a23e531c04954ee8d974514615b74b8219fe

# CMAKE_POLICY_VERSION_MINIMUM lets CMake 4 configure this older project.
RUN set -eux; \
    apk add --no-cache cmake boost-dev; \
    fetch pgrouting "https://codeload.github.com/pgRouting/pgrouting/tar.gz/refs/tags/v${PGROUTING_VERSION}" "$PGROUTING_SHA256"; \
    cmake -S /tmp/pgrouting -B /tmp/pgrouting/build -DCMAKE_BUILD_TYPE=Release -DCMAKE_POLICY_VERSION_MINIMUM=3.5; \
    make -C /tmp/pgrouting/build -j"$(nproc)"; \
    make -C /tmp/pgrouting/build install DESTDIR=/extension; \
    mkdir -p /extension/usr/share/licenses/pgrouting; \
    cp /tmp/pgrouting/LICENSE /extension/usr/share/licenses/pgrouting/; \
    runtime-packages > /runtime-packages

FROM base

LABEL org.opencontainers.image.source="https://github.com/Teams-Work-Ltd/postgres17-extensions" \
    org.opencontainers.image.description="Postgres 17 with PostGIS, pgRouting, pgvector, pg_partman, pg_cron and pg_hint_plan, at Amazon RDS 17.9 extension versions."

ARG PG_MAJOR
ARG POSTGIS_VERSION=3.5.6
ARG PGROUTING_VERSION=3.6.3
ARG PG_PARTMAN_VERSION=5.2.4
ARG PG_CRON_VERSION=1.6.7
ARG PGVECTOR_VERSION=0.8.1
ARG PG_HINT_PLAN_VERSION=1.7.1

COPY --from=ext-builder /runtime-packages /tmp/runtime-packages.ext
COPY --from=postgis-builder /runtime-packages /tmp/runtime-packages.postgis
COPY --from=pgrouting-builder /runtime-packages /tmp/runtime-packages.pgrouting

# uid/gid 999, PGDATA and the volume path match the official Debian postgres:17 image, so its volumes mount as-is.
# postgresql-18-oci-entrypoint-compat only ships docker-entrypoint.sh, which reads PG_MAJOR and also supports 17.
# The extension libraries come from the same packages the build stages linked against.
RUN set -eux; \
    echo 'postgres:x:999:999:PostgreSQL:/var/lib/postgresql:/bin/bash' >> /etc/passwd; \
    echo 'postgres:x:999:' >> /etc/group; \
    apk add --no-cache \
        bash glibc-locale-en tzdata \
        "postgresql-${PG_MAJOR}" \
        "postgresql-${PG_MAJOR}-client" \
        "postgresql-${PG_MAJOR}-contrib" \
        postgresql-18-oci-entrypoint-compat \
        $(cat /tmp/runtime-packages.* | sort -u); \
    rm /tmp/runtime-packages.*; \
    mkdir -p /var/lib/postgresql/data /var/run/postgresql /docker-entrypoint-initdb.d; \
    chown -R postgres:postgres /var/lib/postgresql /var/run/postgresql; \
    chmod 1777 /var/lib/postgresql/data; \
    chmod 3777 /var/run/postgresql

COPY --from=ext-builder /extension/ /
COPY --from=postgis-builder /extension/ /
COPY --from=pgrouting-builder /extension/ /

# Fail the build if any extension library cannot resolve its dependencies. Wolfi has no ldd, so ask the loader.
RUN set -eu; \
    loader=$(ls /lib/ld-linux-*.so.* | head -n 1); \
    for lib in /usr/lib/postgresql${PG_MAJOR}/*.so; do \
        deps=$("$loader" --list "$lib") || { echo "cannot load $lib" >&2; exit 1; }; \
        if echo "$deps" | grep 'not found'; then echo "unresolved libraries in $lib" >&2; exit 1; fi; \
    done

ENV PATH=/usr/libexec/postgresql${PG_MAJOR}:$PATH \
    LANG=en_US.utf8 \
    PG_MAJOR=${PG_MAJOR} \
    PGDATA=/var/lib/postgresql/data \
    POSTGIS_VERSION=${POSTGIS_VERSION} \
    PGROUTING_VERSION=${PGROUTING_VERSION} \
    PG_PARTMAN_VERSION=${PG_PARTMAN_VERSION} \
    PG_CRON_VERSION=${PG_CRON_VERSION} \
    PGVECTOR_VERSION=${PGVECTOR_VERSION} \
    PG_HINT_PLAN_VERSION=${PG_HINT_PLAN_VERSION}

COPY --chmod=755 docker-entrypoint-initdb.d/*.sh /docker-entrypoint-initdb.d/
COPY --chmod=755 docker-upgrade-entrypoint.sh /usr/local/bin/

VOLUME /var/lib/postgresql/data
STOPSIGNAL SIGINT
EXPOSE 5432
ENTRYPOINT ["docker-upgrade-entrypoint.sh"]
CMD ["postgres"]
