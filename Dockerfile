# syntax=docker/dockerfile:1.7
#
# Lineal – Container-Images (docs/15 §3 Betrieb).
#
#   docker build --target server -t lineal-server .   # Binary `lineal` (serve, worker, migrate, import)
#   (Demo-`seed` nur mit --build-arg SERVER_FEATURES=seed, siehe N12 unten; nicht im Prod-Image.)
#   docker build --target web    -t lineal-web .      # nginx: Web-App + Reverse Proxy auf den Server
#
# Zusammen gestartet über `docker compose --profile app up -d` (siehe docker-compose.yml).

ARG RUST_VERSION=1
ARG NODE_VERSION=22

# ---------------------------------------------------------------------------------------------
# Rust: Release-Build des Binaries. rust-toolchain.toml wird bewusst nicht kopiert (das Image
# bringt stable mit; rustfmt/clippy werden für den Build nicht gebraucht).
# LIN-101: trixie wie das Runtime-Image (glibc des Builds darf nicht neuer sein als zur Laufzeit).
FROM rust:${RUST_VERSION}-trixie AS rust-build
WORKDIR /src
# LIN-65 N12: Das Prod-Binary wird ohne das Default-Feature `seed` (und damit ohne lineal-testkit)
# gebaut. `lineal seed --allow-insecure-demo-users` legt sonst Demo-Nutzer mit bekanntem Passwort
# an und gehoert nicht in die Angriffsflaeche des Prod-Image. Der Test-Stack
# (deploy/docker-compose.test.yml) reicht SERVER_FEATURES=seed durch, um den Seed zu behalten.
ARG SERVER_FEATURES=
COPY Cargo.toml Cargo.lock clippy.toml ./
COPY crates ./crates
# Gepatchte Abhängigkeiten (vendor/yrs, siehe PATCH.md).
COPY vendor ./vendor
# lineal-mcp bettet die Fachdoku und den Tool-Snapshot ein (include_str!).
COPY docs ./docs
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    cargo build --release --locked -p lineal-server --no-default-features ${SERVER_FEATURES:+--features "$SERVER_FEATURES"} \
    && install -D -m 0755 target/release/lineal /out/lineal

# ---------------------------------------------------------------------------------------------
# Web: Vite-Build (Codegen läuft gegen das eingecheckte web/schema.graphql).
FROM node:${NODE_VERSION}-bookworm-slim AS web-build
WORKDIR /web
COPY web/package.json web/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --no-audit --no-fund
COPY web ./
RUN npm run build

# ---------------------------------------------------------------------------------------------
# Laufzeit Server: schlankes Debian, kein Root, Daten unter /data.
# S-10/LIN-35: Runtime-Basis per Digest gepinnt (Reproduzierbarkeit; Dependabot-docker bumpt den
# Digest per PR). Index-Digest (Multi-Arch), nicht der Plattform-Digest.
# LIN-101: trixie statt bookworm. bookworm bekommt für OpenSSL 3.0 und einige glibc-CVEs keine
# Fixes mehr (SBOM 11.12.2026); trixie ist auch die Basis von postgres:16 (app-db).
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS server
# LIN-99: Debian-Sicherheitspatches einspielen. Der gepinnte Basis-Digest hinkt debian-security
# hinterher (bookworm 08.12.2026: zlib1g, libpam* offen). APT_PATCH_LEVEL ist der Cache-Bust wie im
# app-db- und web-Stage: bei jedem SBOM-Update aufs SBOM-Datum setzen.
ARG APT_PATCH_LEVEL=2026-12-17
RUN echo "apt patch level: ${APT_PATCH_LEVEL}" \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confold upgrade \
    && apt-get install -y --no-install-recommends ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home-dir /data --shell /usr/sbin/nologin lineal \
    && install -d -o lineal -g lineal /data /data/blobs
COPY --from=rust-build /out/lineal /usr/local/bin/lineal
USER lineal
WORKDIR /data
ENV LINEAL_BIND=0.0.0.0:8080 \
    LINEAL_BLOB_DIR=/data/blobs \
    RUST_LOG=info
VOLUME ["/data"]
EXPOSE 8080
# /healthz ohne curl: Bash-/dev/tcp (nur für `serve` sinnvoll; Compose setzt es je Dienst).
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --retries=5 \
    CMD ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080 && printf 'GET /healthz HTTP/1.0\\r\\n\\r\\n' >&3 && head -1 <&3 | grep -q ' 200 '"]
ENTRYPOINT ["lineal"]
CMD ["serve"]

# ---------------------------------------------------------------------------------------------
# Laufzeit App-DB (LIN-99): offizielles postgres:16 (Debian trixie), per Index-Digest gepinnt
# (Dependabot-docker bumpt ihn), plus Debian-Sicherheitspatches. Hintergrund: Der offizielle
# Digest wird nicht sofort neu gebaut, wenn trixie-security Fixes bringt (07.12.2026: OpenSSL
# 3.5.9 im Image, 3.5.10 in trixie-security). `apt-get upgrade` zieht die Patches derselben
# Debian-Release-Linie nach; Konfiguration, Entrypoint, uid/gid und PGDATA bleiben die des
# Basis-Images.
# PostgreSQL selbst wird per `apt-mark hold` festgehalten: Das Basis-Image hat das pgdg-Repo, ein
# späterer Cache-Bust würde sonst unbemerkt eine neue PG-16-Unterversion einspielen. Ein
# PG-Update läuft bewusst über einen neuen Basis-Digest.
# APT_PATCH_LEVEL ist der Cache-Bust wie APK_PATCH_LEVEL im web-Stage (LIN-97): bei jedem
# SBOM-Update aufs SBOM-Datum setzen, sonst nimmt Docker den RUN aus dem Layer-Cache.
# LIN-102: gosu (Rechte-Abgabe im Entrypoint) wird mit aktuellem Go neu gebaut. Das gosu im
# Basis-Image ist mit go1.24.6 gebaut; jede neue Go-stdlib-CVE landete sonst als Ausnahme in der
# SBOM. Bei neuen Go-stdlib-Befunden den golang-Digest heben (Dependabot-docker).
FROM golang:1.27-trixie@sha256:0927a69e8e51ee2a7c8a9eebd81faf0dc9b363f3192a7e84f8c9b41635565f3c AS gosu-build
# Tag 1.20 (kein Go-Semver-Tag, daher git statt `go install`); Commit gepinnt, Abgleich im RUN.
ARG GOSU_VERSION=1.20
ARG GOSU_COMMIT=29b939aa5bd4dc588af765b8248f6e39150d2565
RUN git clone --quiet --depth 1 --branch ${GOSU_VERSION} https://github.com/tianon/gosu /src/gosu \
    && cd /src/gosu \
    && test "$(git rev-parse HEAD)" = "${GOSU_COMMIT}" \
    && CGO_ENABLED=0 go build -trimpath -ldflags='-d -w' -o /out/gosu . \
    && /out/gosu --version

FROM postgres:18@sha256:5bf055c7e002b432aea71501b03b09c53097f68e4456a87529efb48637fae579 AS app-db
COPY --from=gosu-build /out/gosu /usr/local/bin/gosu
ARG APT_PATCH_LEVEL=2026-12-17
RUN echo "apt patch level: ${APT_PATCH_LEVEL}" \
    && apt-mark hold $(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 'postgresql*' 'libpq*' \
         | awk '$1 == "ii" { print $2 }') \
    && apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confold upgrade \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------------------------
# Laufzeit Web: nginx (unprivilegiert, Port 8080) liefert die SPA aus und leitet API-Pfade weiter.
# S-10/LIN-35: nginx auf die stabile 1.28-Linie (1.27 war abgekündigt), per Index-Digest gepinnt.
FROM nginxinc/nginx-unprivileged:1.31-alpine@sha256:b5047b9b76845eac124358373c6852377c52e4b05834a47647e955dd91cb8f1e AS web
# Alpine-Sicherheitspatches einspielen: nginxinc baut die 1.28-alpine-Linie nicht neu, der
# gepinnte Basis-Digest bringt daher veraltete Pakete (libssl3/libcrypto3, curl, libexpat,
# libpng, zlib ...). `apk upgrade` zieht die aktuellen Patches derselben Alpine-Release-Linie
# nach; der Basis-Digest bleibt gepinnt (reproduzierbare Grundlage). Muss als root laufen,
# danach zurück auf die unprivilegierte uid 101 des Basis-Images.
#
# LIN-67-Fix (CVE-2026-42945/-49975/-27654/-9256): Das Basis-Image pinnt in /etc/apk/world nginx
# UND seine Zusatzmodule (geoip, image-filter, njs, xslt) auf die exakte Basis-Version. Weil die
# Module im Alpine-Repo der nginx-Sicherheitsversion hinterherhinken, haelt dieser Exakt-Pin auch
# nginx selbst zurueck — `apk upgrade` kann die nginx-CVEs sonst nicht schliessen. lineal nutzt
# keines der Module (kein load_module in deploy/nginx.conf), daher werden sie entfernt; danach
# loest `apk add --upgrade nginx` (ohne Version) den Pin und zieht die jeweils neueste nginx-
# Patchversion derselben 1.28-Linie.
# Cache-Bust für den apk-Patch-Layer (LIN-97): Basis-Digest UND die apk-Befehle sind gepinnt/
# unveraendert; Docker wuerde diesen RUN sonst aus dem Layer-Cache nehmen und neue Alpine-
# Sicherheitspatches NICHT ziehen (Prod blieb so z. B. auf libssl3/libcrypto3 3.5.9-r0 stehen,
# obwohl r2 verfuegbar ist). Kein reproduzierbarer Patch-Stand — `apk upgrade` zieht, was zum
# BUILD-Zeitpunkt in der Alpine-Release-Linie aktuell ist. Dieser Wert ist der manuelle Ausloeser:
# bei jedem SBOM-Update aufs SBOM-Datum setzen, das aendert den Cache-Key des folgenden RUN und
# erzwingt einen frischen `apk upgrade`.
ARG APK_PATCH_LEVEL=2026-12-20
USER root
RUN echo "apk patch level: ${APK_PATCH_LEVEL}" \
    && apk --no-cache del nginx-module-geoip nginx-module-image-filter nginx-module-njs nginx-module-xslt \
    && apk --no-cache add --upgrade nginx \
    && apk --no-cache upgrade
USER 101
# deploy/nginx.conf ist eine Vorlage: der konkrete Datei-Host steht als Platzhalter
# `${LINEAL_FILES_HOST}` darin (keine echte Domain in der öffentlichen Quelle). Hier – zur
# BUILD-Zeit – wird er gerendert; NICHT zur Laufzeit über das `templates/`-Verfahren von nginx,
# weil der Container `read_only` läuft (docker-compose.yml) und conf.d dann nicht beschreibbar ist.
# Wert: Build-Arg LINEAL_FILES_HOST, sonst der Host-Teil von LINEAL_FILES_BASE_URL (ohne Schema,
# Port, Pfad), sonst der Platzhalter lineal-files.example.org. `envsubst` substituiert NUR diese
# eine Variable, damit nginx-Variablen wie $host/$remote_addr/$lineal_upstream unangetastet bleiben.
ARG LINEAL_FILES_HOST=
ARG LINEAL_FILES_BASE_URL=
COPY deploy/nginx.conf /tmp/nginx.conf.template
USER root
RUN host="${LINEAL_FILES_HOST}"; \
    if [ -z "$host" ] && [ -n "${LINEAL_FILES_BASE_URL}" ]; then \
      host="${LINEAL_FILES_BASE_URL#*://}"; host="${host%%/*}"; host="${host%%:*}"; \
    fi; \
    [ -n "$host" ] || host="lineal-files.example.org"; \
    LINEAL_FILES_HOST="$host" envsubst '${LINEAL_FILES_HOST}' \
      < /tmp/nginx.conf.template > /etc/nginx/conf.d/default.conf \
    && rm -f /tmp/nginx.conf.template \
    && grep -q "server_name $host;" /etc/nginx/conf.d/default.conf
USER 101
# Snippet mit den Sicherheits-Headern NUR nach snippets/ (nicht conf.d/, siehe Datei-Kopf):
# conf.d/*.conf würde auf http-Ebene gelten und die Header auf jede Antwort doppeln.
COPY deploy/security-headers.conf /etc/nginx/snippets/lineal-security-headers.conf
COPY --from=web-build /web/dist /usr/share/nginx/html
EXPOSE 8080
