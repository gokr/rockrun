# Rockrun homepage (www.rockrun.win): a Nim + MummyX server serving the static
# site in this directory (website/) and, later, server-side features for the
# homepage.
#
# The image is built on wowbagger by Arcane (build: + image: in
# docker-compose.yml), matching roadslesstaken/ktd2/ratatosk. The build context
# is the website/ directory only, so neither the ORX library nor the game
# sources enter the build.

FROM nimlang/nim:2.2.8 AS builder

WORKDIR /src

# Dependencies first, so the layer is reused until the nimble file changes.
# The nimble file pins MummyX by git commit (see server/rockrunwebsite.nimble).
COPY server/rockrunwebsite.nimble ./
RUN nimble --verbose install -y --depsOnly

COPY server/ ./
RUN nim c -d:release --threads:on --mm:orc -o:/out/rockrunwebsite rockrunwebsite.nim

FROM debian:bookworm-slim AS runtime

# The published base tag lags security updates; upgrade as part of the build
# (the same fix ktd2/roadslesstaken apply to their alpine bases).
RUN apt-get update -y \
 && apt-get upgrade -y \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/*

# A fixed unprivileged account; the site tree is read-only, so no data volume.
RUN groupadd --gid 10001 site \
 && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin site

WORKDIR /app
COPY --from=builder /out/rockrunwebsite ./rockrunwebsite
# index.html is stamped with the current version and releases.html is
# generated from CHANGELOG.md - both by tools/genwebsite.py, committed.
COPY index.html releases.html rockrun.css ./public/
COPY assets/ ./public/assets/

ENV PORT=8080 STATIC_DIR=/app/public
EXPOSE 8080
USER site

# A real HTTP probe: the server asks its own /healthz (the image has no curl).
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD ["/app/rockrunwebsite", "--healthcheck"]

CMD ["./rockrunwebsite"]
