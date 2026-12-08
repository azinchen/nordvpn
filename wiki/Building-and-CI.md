How the image is built, tested, published and released. Useful for contributors; nothing here is needed to run the container.

## Building locally

```bash
git clone https://github.com/azinchen/nordvpn.git
cd nordvpn
docker build -t nordvpn:local .
```

The build needs network access: it downloads the OpenVPN source tarball from GitHub, the s6-overlay release tarballs and Alpine packages. Build arguments:

| ARG | Default | Purpose |
|---|---|---|
| `OPENVPN_VERSION` | pinned in Dockerfile | OpenVPN release built from source |
| `IMAGE_VERSION` / `BUILD_DATE` | `N/A` | Baked into the OCI labels and the startup banner by CI |

The Alpine base (`FROM alpine:X.Y.Z` on every stage) and the s6-overlay release (`ENV PACKAGEVERSION` in the s6 builder stage) are pinned in the Dockerfile and bumped by the maintenance workflow (below).

Multi-arch:

```bash
docker buildx build --platform linux/amd64,linux/arm64 -t nordvpn:local .
```

The Dockerfile builds every platform that both Alpine and s6-overlay provide; see [Supported Platforms](Supported-Platforms) for the published subset and the two extra buildable ones.

## Build stages

The Dockerfile is a four-stage build; only the last stage ends up in the image.

| Stage | What it does |
|---|---|
| `s6-builder` | Downloads the [s6-overlay](https://github.com/just-containers/s6-overlay) release tarballs for the target architecture (`TARGETARCH` / `TARGETVARIANT` are mapped to s6-overlay's names) and unpacks them |
| `openvpn-builder` | Downloads the OpenVPN `OPENVPN_VERSION` source, builds OpenVPN with iproute2, plugins, LZO and LZ4 support (no PAM plugin) and strips the binary |
| `rootfs-builder` | Copies `root/` into place, fixes permissions, minifies the JSON data files, substitutes `__IMAGE_VERSION__` / `__BUILD_DATE__` in the entrypoint banner and merges the s6-overlay files and the OpenVPN binary |
| final | `alpine:X.Y.Z` plus the pinned runtime packages (curl, iptables + iptables-legacy, jq, bind-tools, libraries OpenVPN links against), the `nordvpn` system user and the `HEALTHCHECK` instruction; receives the assembled rootfs |

## OpenVPN: built from source

The image does **not** use the Alpine `openvpn` package. It builds the unmodified upstream OpenVPN source, so the OpenVPN version is pinned independently of the Alpine release and the bump job can pick up a new upstream release (including security fixes) as soon as it is published. Earlier releases applied the Tunnelblick XOR patches here; they were dropped when NordVPN retired its obfuscated OpenVPN servers (see [Technologies](Technologies#xor-obfuscation-removed)).

## Version pinning

Every APK package in the Dockerfile is pinned to an exact version, so builds are reproducible and upgrades are explicit, reviewable diffs. `scripts/update-apk-versions.sh` refreshes the pins in every build stage. It reads Alpine's package index (`APKINDEX.tar.gz`, main and community) for the Dockerfile's Alpine branch, for every architecture the branch has on the mirror at that moment. It keeps no list of architectures and does not look at which platforms the workflows build.

A package with the same version on every architecture has one plain pin. When Alpine's builders disagree (one architecture is behind the others), the script writes the pins for all of them on the package's line, and the build picks its own by Alpine's architecture name:

```dockerfile
    nftables="$(case "$(apk --print-arch)" in riscv64) echo 1.1.6-r1 ;; *) echo 1.1.7-r1 ;; esac)" \
```

The line goes back to a plain pin on the first run after the architectures agree again. Such a line can appear for an architecture that is not published; the published images are the same with or without it.

To run it by hand (it needs `curl`, `tar` and `awk`):

```bash
./scripts/update-apk-versions.sh Dockerfile
```

OpenVPN, Alpine and s6-overlay are pinned via the `ARG` / `FROM` / `ENV` lines above and bumped by CI. The Alpine bump waits for the platforms: Docker Hub gets a new `alpine` tag one architecture at a time, so the job reads `PLATFORMS` from `ci-build-deploy.yml` and moves to the highest newer tag that has an image for every one of them; until then the Dockerfile stays on the current version.

Packages that come with the base image (`busybox`, OpenSSL's `libcrypto3`/`libssl3`, `zlib`) stay at the base image's versions until Alpine publishes a new one, so a security fix released in between does not reach the image on its own. Such a fix is pinned in the **security fix section** of the final stage's `RUN` step: the lines between `echo "**** install security fix packages ****"` and the next `echo "**** ..."` line. It is part of the step that installs the other packages, so it adds no layer to the image.

```dockerfile
RUN echo "**** install security fix packages ****" && \
    apk --no-cache --no-progress add \
        busybox=1.38.0-r10 \
        && \
    echo "**** install mandatory packages ****" && \
    apk --no-cache --no-progress add \
        ...
```

The update script keeps those pins current like any other. A new base image already contains the fixes, so the Alpine bump calls the script with `--drop-security-fixes`: it empties the section (the `echo` line stays) and the removed pins are listed in the bump PR. The script never changes the Alpine version itself; it works with the one in the Dockerfile. A pin is added to the section by hand the next time a scan flags a base package that has a fixed version in the Alpine repository.

The script has its own tests, `scripts/test-update-apk-versions.sh`: they build a small mirror in a temporary directory and run the updater against it. CI runs them when anything under `scripts/` changes.

## CI workflows

| Workflow | Trigger | What it does |
|---|---|---|
| `ci-build-deploy` | every push and PR | Build and push. Branches: amd64 only → GHCR, tagged with the branch name; a pull request that changes the `Dockerfile` is built for the full platform matrix, so a package pin that is wrong on one architecture fails the PR and not `main`. `main`: full platform matrix → GHCR `:dev`. Release tags: full matrix → Docker Hub + GHCR, `:<version>` and `:latest`, then the Docker Hub description is refreshed from the README and the built image is scanned (`security-docker`) |
| `ci-live-tests` | push to `main`, every PR from a branch of this repository | Asks the maintainer's test server to run the live test suite against the commit: the image is built and exercised in a lab of virtual machines (connection, kill switch, server selection, local network, gateway mode, reconnection). The full suite runs on an Ubuntu Docker host; the tests that depend on the host run again on Fedora with SELinux enforcing and on a host with a 4.4 kernel and legacy iptables only, as on common NAS units. The results arrive as the commit statuses `live-tests/ubuntu`, `live-tests/fedora` and `live-tests/kernel44` and as a comment on the PR. Does nothing where its secrets are missing, such as in a fork; PRs from forks are not tested automatically |
| `security-docker` | daily schedule, manual, called by CI | Trivy and Grype scans of the published image (or the just-built tag), results uploaded to the Security tab |
| `security-comprehensive` | push / PR to `main`, weekly | Super-Linter plus Trivy filesystem and Dockerfile/config scans, results uploaded to the Security tab |
| `maintenance-updates` | daily schedule, manual | Bot PRs, one per change: server lists in the wiki, `countries.json` / `groups.json` / `technologies.json`, the OpenVPN template, the NordVPN API IPs, OpenVPN bump, APK pin refresh, s6-overlay bump, Alpine base bump |
| `maintenance-cleanup` | weekly schedule, manual | Prunes old GHCR and Docker Hub tags with [container-registry-pruner](https://github.com/azinchen/container-registry-pruner): release tags older than a year, development tags older than 90 days, keeping the latest per minor version; dry-run by default when run manually |
| `wiki-publish` | tag push, manual | Mirrors the repository's `wiki/` folder into the GitHub wiki, so the published wiki always matches the latest release |

Dependabot keeps the GitHub Actions versions current with weekly PRs. Platform matrix for `main` and releases: `linux/386, linux/amd64, linux/arm/v6, linux/arm/v7, linux/arm64, linux/riscv64`.

### Bot PR labels

The maintenance workflow labels its PRs so release notes can be generated from them: `dependencies` for the APK, s6-overlay, Alpine and OpenVPN bumps, `data` for the server-list and data-file refreshes. Dependabot PRs carry `dependencies`, `github-actions` and `automation`.

## Image tags

| Tag | Meaning |
|---|---|
| `latest` | Latest release (Docker Hub + GHCR) |
| `7.4.0` | A specific release — the git tag without its `v` prefix |
| `dev` | Current `main` branch, full platform matrix (GHCR only) |
| `<branch>` | Development branch build, amd64 only (GHCR only); `/` in the branch name becomes `-` |

## Releases

### Version scheme

Releases are tagged **`vX.Y.Z`** (semantic versioning; the Docker tag drops the `v`). The minor version is bumped for new variables, behavior changes, base-image or OpenVPN upgrades and larger documentation work; the patch version for a release that only carries security or bug fixes.

### Cutting a release

1. Make sure `main` is green and the bot PRs you want included are merged.
2. Create the GitHub release for the new tag on `main` (`gh release create vX.Y.Z --target <sha> --title vX.Y.Z --notes-file notes.md`, or the web UI). Pushing the tag triggers CI: the full platform matrix is built and pushed as `:X.Y.Z` and `:latest` to Docker Hub and GHCR, the image is scanned, and the wiki is published.
3. Fill the release description using the format below.

### Release description format

The format lives at [`.github/RELEASE_TEMPLATE.md`](https://github.com/azinchen/nordvpn/blob/main/.github/RELEASE_TEMPLATE.md). Structure:

- a one-or-two-sentence summary of why to upgrade — security updates lead with **"Security update — upgrading is recommended."**, and server-list changes name the added or removed locations;
- **📥 Pull this release** — the two `docker pull` lines and the multi-arch line;
- **⬆️ Upgrade notes** — required actions or behavior changes, or "No action required", with deep links into this wiki;
- **✨ Features / 🐛 Bug Fixes / ♻️ Refactoring / 📖 Documentation / 🌍 Data Updates / 📦 Package Updates / 🔧 CI/CD Updates** — hand-written, user-facing entries with PR references; package security bumps link their CVEs or advisories and say what the package does in this image;
- **🧩 Component versions** — OpenVPN, Alpine Linux, s6-overlay, read from the Dockerfile at the tag;
- **Contributors** and the **Full Changelog** compare link.

**Generate release notes** ([`.github/release.yml`](https://github.com/azinchen/nordvpn/blob/main/.github/release.yml) categorizes merged PRs by label into the same section titles) can seed the section contents — rewrite the entries in user-facing wording rather than shipping raw PR titles.
