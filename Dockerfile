# ---------------------------------------------------------------------------
# brig·id forest — multi-stage production image
#
# Three stages:
#   1. ui-builder  — Node.js: build the interface → dist/
#   2. rust-builder — Rust: compile the forest binary (release), with the
#                     interface embedded in it
#   3. runtime     — distroless: the forest binary, and nothing else
#
# Prepare the UI source before building (option A — local copy):
#   cp -r /workspaces/app ./ui   # or: ln -sf ../app ui
#   docker build -t brigid/forest:dev .
#
# Named-context variant (BuildKit, recommended for CI):
#   docker buildx build \
#     --build-context ui-src=/path/to/brig-id-app \
#     -t brigid/forest:dev .
#
# To run it: deploy/compose.yaml (a database, the initialisation, two nodes
# and what stands in front of them).
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Stage 1 — UI Build
# ---------------------------------------------------------------------------
# The `ui/` directory in the build context must contain the brig-id/app
# source (package.json, src/, public/, …). A placeholder `ui/.gitkeep` is
# committed to the repo; populate it before running `docker build`.
#
# Without it (placeholder only) the image does not build: a released server
# carries its interface, and the Rust stage refuses to compile without one.
#
# The interface builds from the public npm registry alone: no token, no key.
FROM node:22-slim@sha256:c88745c2d38bc82ba20d2bdfdb18423b1d2b8968dbcfc6dbae140044ed14b31e AS ui-builder
WORKDIR /ui
# Pin the pnpm version matching the app repo's packageManager field.
ENV PNPM_HOME="/pnpm"
ENV PATH="$PNPM_HOME:$PATH"
RUN corepack enable
COPY ui/ ./
RUN if [ -f package.json ]; then \
      pnpm install --frozen-lockfile && \
      pnpm build; \
    else \
      echo "ui/ holds no interface: copy or check out brig-id/app there" >&2; \
      exit 1; \
    fi

# ---------------------------------------------------------------------------
# Stage 2 — Build the Rust binary
# ---------------------------------------------------------------------------
# Pin the builder image to an immutable digest so rebuilds are deterministic
# and supply-chain risk from upstream tag movement is bounded. Bump the
# digest together with the human-readable tag when upgrading Rust.
#
# The builder's Debian must match the runtime's (distroless cc-debian12 =
# bookworm, glibc 2.36): the binary links against the builder's glibc, so a
# newer one (trixie, 2.41) gives "GLIBC_2.38 not found" at startup. Always the
# `-bookworm` variant, never the bare `-slim` tag, which follows Debian.
FROM rust:1.100-slim-bookworm@sha256:47145dcd375f5f2a29b245a79009b5a341c6001cf42e9bff5f5e5ab9f4abf16a AS rust-builder

WORKDIR /build

# Cap parallel codegen jobs. This is a separate BuildKit build environment
# from the devcontainer's own shell — the devcontainer's CARGO_BUILD_JOBS
# setting (see roots/.devcontainer/devcontainer.json) does not reach here,
# and this workspace's dependency graph (sqlx macros, tonic/prost codegen,
# ml-kem/ml-dsa, rustls, axum, ...) can spawn enough concurrent rustc
# processes to exhaust a host's memory during `cargo build --release`
# below, which is a plausible trigger for host-level instability on a
# memory-constrained Docker Desktop setup.
ENV CARGO_BUILD_JOBS=4

# ca-certificates: for `cargo` to fetch the git dependencies over HTTPS.
# Nothing else: the server links no library of the system but the C library
# (no OpenSSL since webauthn-rs 0.6; TLS is rustls on aws-lc, built from its
# own sources by cargo).
RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates && \
    rm -rf /var/lib/apt/lists/*

# Copy manifests first so dependency layers are cached separately from source.
COPY Cargo.toml Cargo.lock ./

# Build a dummy binary to cache all dependencies.
RUN mkdir src && echo 'fn main() {}' > src/main.rs && \
    cargo build --release --locked && \
    rm -rf src

# Copy real source files, and the built interface for `build.rs` to embed:
# a release build fails without it, and without its list of script hashes.
COPY build.rs ./
COPY src/ ./src/
COPY --from=ui-builder /ui/dist /ui-dist
ENV BRIGID_UI_DIST=/ui-dist

# Force recompile of the application code (preserve cached deps).
RUN touch src/main.rs && \
    cargo build --release --locked

# ---------------------------------------------------------------------------
# Stage 3 — Runtime (distroless, minimal attack surface)
# ---------------------------------------------------------------------------
# Pin runtime image to an immutable digest — same rationale as the builder:
# deterministic rebuilds and bounded supply-chain exposure. The `cc-debian12`
# variant has the C library and libgcc the dynamically-linked binary needs,
# from the same Debian 12 (bookworm) as the builder. Re-pin whenever the
# runtime base is refreshed.
#
# This MUST be the multi-arch index digest (mediaType
# application/vnd.oci.image.index.v1+json), not a single-platform manifest
# digest — pinning the latter silently locks this FROM to one architecture
# regardless of `--platform` during a multi-arch buildx build, so an arm64
# forest binary gets copied into an amd64 base and fails at container start
# with "exec: no such file or directory" (missing aarch64 interpreter).
# Verify with: docker manifest inspect gcr.io/distroless/cc-debian12@sha256:<digest>
# and check "mediaType" at the top level before trusting a re-pin.
FROM gcr.io/distroless/cc-debian12@sha256:e5d81ddde149641e2a9ba55be4545bc125c67de07508b03ba4c22e6eb0ded5aa AS runtime

# Copy the compiled binary from the Rust build stage.
COPY --from=rust-builder /build/target/release/forest /forest

# The interface is inside the binary: nothing else to copy.

# A node writes nothing to disk: its database is elsewhere.

# Run as non-root user (UID 65532 = nonroot in distroless).
USER nonroot:nonroot

EXPOSE 8080

# Liveness: the binary probes its own /health (distroless has no shell or
# curl). Exec form, so no shell is needed. Swarm restarts an unhealthy task.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD ["/forest", "healthcheck"]

ENTRYPOINT ["/forest"]
