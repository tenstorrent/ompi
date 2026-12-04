#!/usr/bin/env bash
#
# Tenstorrent packaging; not part of upstream Open MPI.
#
# Builds the ULFM Open MPI that tt-metal links against, with UCX, and packs it
# as a .deb for bare-metal hosts.
#
# The build is tt-metal's own: this fetches install-ucx.sh and
# install-openmpi.sh from tt-metal at TT_METAL_REF and runs them the way
# tt-metal's dockerfile/Dockerfile.tools does, with UCX inside the Open MPI
# prefix. The package and tt-metal's container images therefore come from one
# recipe. The source is upstream open-mpi/ompi at OMPI_COMMIT_SHA, not this
# checkout.
#
# Run as root in a throwaway Ubuntu container: it installs build packages with
# apt and installs into /opt before packaging.
#
#   docker run --rm -v "$PWD:/w" -w /w ubuntu:22.04 \
#       .github/scripts/tt-build-ulfm-deb.sh
#
# The .deb and its .sha256 are written to OUT_DIR (default ./dist).

set -euo pipefail

# ---------------------------------------------------------------------------
# What gets built. Change these in a pull request, not at run time, so a
# published package can be traced to a commit of this file.
# ---------------------------------------------------------------------------

# Open MPI tag and the commit it points to, UCX release and its tarball
# checksum. Keep in step with ARG OMPI_VERSION / OMPI_COMMIT_SHA / UCX_VERSION /
# UCX_SHA256 in tt-metal's dockerfile/Dockerfile.tools.
OMPI_TAG="${OMPI_TAG:-v5.0.7}"
OMPI_COMMIT_SHA="${OMPI_COMMIT_SHA:-29341e55efaabf7a6968444b4bb6f1f1fb40d664}"
UCX_VERSION="${UCX_VERSION:-1.22.0}"
UCX_SHA256="${UCX_SHA256:-258941cddd14ca60d38c0d31b9b09ec1052c901086841011a498da8b55a3cb24}"

# tt-metal commit the two install scripts are taken from. A full commit SHA,
# so the recipe cannot change underneath a pinned build.
TT_METAL_REF="${TT_METAL_REF:-ce216a0e966a571bc8724083ebbc89c1a2a34b41}"

# Package name and Debian revision.
#
# v5.0.7 is packaged as plain "openmpi-ulfm", the name of the 5.0.7-1 package
# already on the hosts, so this build upgrades it in place: same name, same
# prefix. Any other Open MPI version must use its own name
# ("openmpi-ulfm-<tag>", as the v5.0.10 release does). Under the plain name
# dpkg would treat it as an upgrade of 5.0.7 and delete
# /opt/openmpi-v5.0.7-ulfm, which hosts still need for images pinned to it.
PKG_NAME="${PKG_NAME:-openmpi-ulfm}"
PKG_REVISION="${PKG_REVISION:-2}"

OUT_DIR="${OUT_DIR:-$PWD/dist}"
MAINTAINER="${MAINTAINER:-tenstorrent/ompi GitHub Actions <noreply@github.com>}"

# ---------------------------------------------------------------------------

PKG_VERSION="${OMPI_TAG#v}"
PREFIX="/opt/openmpi-${OMPI_TAG}-ulfm"
# The file name keeps the unversioned "openmpi-ulfm_" stem whatever PKG_NAME
# is: existing consumers build their download URL from it.
DEB_FILE="openmpi-ulfm_${PKG_VERSION}-${PKG_REVISION}_amd64.deb"

# The plain package owns /usr/local/bin/mpirun-ulfm, as 5.0.7-1 does. A
# versioned package only creates a versioned link and leaves the plain one to
# whoever manages the host.
if [[ "${PKG_NAME}" == "openmpi-ulfm" ]]; then
    LAUNCHER_LINK="/usr/local/bin/mpirun-ulfm"
else
    LAUNCHER_LINK="/usr/local/bin/mpirun-ulfm-${OMPI_TAG}"
fi

die() {
    echo "E: $*" >&2
    exit 1
}

[[ ${EUID} -eq 0 ]] || die "run as root, in a throwaway container"
command -v apt-get >/dev/null || die "this script expects an apt-based distro"
[[ "$(dpkg --print-architecture)" == "amd64" ]] || die "only amd64 is packaged"
[[ "${TT_METAL_REF}" =~ ^[0-9a-f]{40}$ ]] || die "TT_METAL_REF must be a full commit SHA, got '${TT_METAL_REF}'"
[[ "${OMPI_COMMIT_SHA}" =~ ^[0-9a-f]{40}$ ]] || die "OMPI_COMMIT_SHA must be a full commit SHA, got '${OMPI_COMMIT_SHA}'"
[[ -n "${UCX_SHA256}" ]] || die "UCX_SHA256 must be set"
[[ ! -e "${PREFIX}" ]] || die "${PREFIX} already exists; this would package whatever is in it"
if [[ "${PKG_NAME}" == "openmpi-ulfm" && "${OMPI_TAG}" != "v5.0.7" ]]; then
    die "PKG_NAME=openmpi-ulfm is reserved for v5.0.7; use openmpi-ulfm-${OMPI_TAG} for ${OMPI_TAG}"
fi

echo "==> ${PKG_NAME} ${PKG_VERSION}-${PKG_REVISION}: Open MPI ${OMPI_TAG} (${OMPI_COMMIT_SHA}), UCX ${UCX_VERSION}, prefix ${PREFIX}"

# ---------------------------------------------------------------------------
# 1. Build packages
# ---------------------------------------------------------------------------
# The Ubuntu counterparts of what Dockerfile.tools installs in its
# openmpi-builder stage. hwloc and libevent come from the distro, as in the
# 5.0.7-1 package. libpmix-dev is deliberately absent: Ubuntu 22.04's PMIx is
# too old for Open MPI 5, and the bundled PMIx and PRRTE must be built and
# shipped (bin/prted, include/pmix_tool.h). binutils-dev is absent too, so UCX
# does not pick up a dependency on a versioned libbfd.
echo "==> Installing build packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends \
    autoconf \
    automake \
    bison \
    build-essential \
    bzip2 \
    ca-certificates \
    curl \
    dpkg-dev \
    flex \
    gfortran \
    git \
    libevent-dev \
    libhwloc-dev \
    libibverbs-dev \
    libnuma-dev \
    librdmacm-dev \
    libtool \
    m4 \
    perl \
    pkg-config \
    python3 \
    zlib1g-dev

# ---------------------------------------------------------------------------
# 2. Build UCX and Open MPI with tt-metal's scripts
# ---------------------------------------------------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

echo "==> Fetching tt-metal's install scripts at ${TT_METAL_REF}"
for script in install-ucx.sh install-openmpi.sh; do
    curl -fsSL --retry 3 -o "${WORK}/${script}" \
        "https://raw.githubusercontent.com/tenstorrent/tt-metal/${TT_METAL_REF}/dockerfile/scripts/${script}"
done

echo "==> Building UCX ${UCX_VERSION} into ${PREFIX}"
UCX_VERSION="${UCX_VERSION}" \
    UCX_SHA256="${UCX_SHA256}" \
    UCX_PREFIX="${PREFIX}" \
    UCX_JOBS="$(nproc)" \
    bash "${WORK}/install-ucx.sh"

echo "==> Building Open MPI ${OMPI_TAG} into ${PREFIX}"
OMPI_VERSION="${OMPI_TAG}" \
    OMPI_COMMIT_SHA="${OMPI_COMMIT_SHA}" \
    UCX_PREFIX="${PREFIX}" \
    INSTALL_DIR=/opt \
    bash "${WORK}/install-openmpi.sh"

[[ -x "${PREFIX}/bin/mpirun" ]] || die "${PREFIX}/bin/mpirun is missing after the build"

# ---------------------------------------------------------------------------
# 3. Stage the payload
# ---------------------------------------------------------------------------
echo "==> Staging ${PREFIX}"
STAGE="${WORK}/stage"
mkdir -p "${STAGE}/opt" "${STAGE}/DEBIAN"
cp -a "${PREFIX}" "${STAGE}/opt/"

# ---------------------------------------------------------------------------
# 4. Runtime dependencies, from what the binaries actually link
# ---------------------------------------------------------------------------
# The 5.0.7-1 package listed its dependencies by hand. With UCX the list
# grows (librdmacm, libnuma, ...), so let dpkg-shlibdeps derive it.
# dpkg-shlibdeps insists on a debian/control in its working directory; an
# empty one is enough. Libraries inside the prefix belong to no package, which
# --ignore-missing-info downgrades from an error to a warning.
echo "==> Computing runtime dependencies"
mapfile -t ELF_FILES < <(
    find "${STAGE}${PREFIX}/bin" "${STAGE}${PREFIX}/lib" -type f \
        -exec sh -c '[ "$(head -c 4 "$1" | tail -c 3)" = ELF ]' _ {} \; -print
)
[[ ${#ELF_FILES[@]} -gt 0 ]] || die "no ELF files found under ${STAGE}${PREFIX}"

mkdir -p "${WORK}/shlibdeps/debian"
: > "${WORK}/shlibdeps/debian/control"
DEPENDS="$(
    cd "${WORK}/shlibdeps"
    dpkg-shlibdeps -O --ignore-missing-info \
        -l"${PREFIX}/lib" -l"${PREFIX}/lib/ucx" \
        "${ELF_FILES[@]}" | sed -n 's/^shlibs:Depends=//p'
)"
[[ -n "${DEPENDS}" ]] || die "dpkg-shlibdeps produced no dependencies"
echo "    Depends: ${DEPENDS}"

# UCX without verbs still builds, and then runs everything over TCP. The RDMA
# libraries showing up as dependencies is the proof it was linked against them.
for lib in libibverbs1 librdmacm1; do
    [[ "${DEPENDS}" == *"${lib}"* ]] || die "${lib} is not a dependency: UCX was built without RDMA support"
done

# ---------------------------------------------------------------------------
# 5. Control files
# ---------------------------------------------------------------------------
INSTALLED_KB="$(du -sk "${STAGE}/opt" | cut -f1)"
cat > "${STAGE}/DEBIAN/control" <<EOF
Package: ${PKG_NAME}
Version: ${PKG_VERSION}-${PKG_REVISION}
Section: libs
Priority: optional
Architecture: amd64
Maintainer: ${MAINTAINER}
Installed-Size: ${INSTALLED_KB}
Depends: ${DEPENDS}
Homepage: https://github.com/tenstorrent/ompi
Description: Open MPI ${PKG_VERSION} with ULFM fault tolerance and UCX
 Open MPI ${OMPI_TAG} built with User-Level Failure Mitigation (ULFM) and
 UCX ${UCX_VERSION} (RC and UD verbs, for RoCE), installed to ${PREFIX}.
 UCX is opt-in: the default PML is ob1; select it with --mca pml ucx.
 .
 Built from open-mpi/ompi ${OMPI_COMMIT_SHA}
 with tt-metal's install scripts at ${TT_METAL_REF}.
EOF

cat > "${STAGE}/DEBIAN/postinst" <<EOF
#!/bin/sh
set -e
mkdir -p "$(dirname "${LAUNCHER_LINK}")"
ln -sf "${PREFIX}/bin/mpirun" "${LAUNCHER_LINK}" || true
exit 0
EOF

# Remove the link when the package is removed, not when it is upgraded, and
# only if it still points into this prefix.
cat > "${STAGE}/DEBIAN/prerm" <<EOF
#!/bin/sh
set -e
if [ "\$1" = remove ] && [ "\$(readlink "${LAUNCHER_LINK}" 2>/dev/null)" = "${PREFIX}/bin/mpirun" ]; then
    rm -f "${LAUNCHER_LINK}"
fi
exit 0
EOF
chmod 0755 "${STAGE}/DEBIAN/postinst" "${STAGE}/DEBIAN/prerm"

# ---------------------------------------------------------------------------
# 6. Build and check the package
# ---------------------------------------------------------------------------
echo "==> Building ${DEB_FILE}"
mkdir -p "${OUT_DIR}"
dpkg-deb --root-owner-group --build "${STAGE}" "${OUT_DIR}/${DEB_FILE}"

# Everything must live under the prefix, or packages of different versions
# would collide.
STRAY="$(
    dpkg-deb -c "${OUT_DIR}/${DEB_FILE}" | awk '{print $6}' \
        | grep -v "^\./opt/openmpi-${OMPI_TAG}-ulfm/" | grep -v '^\./\(opt/\)\?$' || true
)"
[[ -z "${STRAY}" ]] || die "the package ships files outside ${PREFIX}: ${STRAY}"

(cd "${OUT_DIR}" && sha256sum "${DEB_FILE}" > "${DEB_FILE}.sha256")

echo "==> Done"
dpkg-deb -I "${OUT_DIR}/${DEB_FILE}"
cat "${OUT_DIR}/${DEB_FILE}.sha256"
