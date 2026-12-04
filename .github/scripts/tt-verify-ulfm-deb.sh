#!/usr/bin/env bash
#
# Tenstorrent packaging; not part of upstream Open MPI.
#
# Installs a package built by tt-build-ulfm-deb.sh on a clean Ubuntu and checks
# it: the dependencies resolve from the archive, the upgrade from the published
# 5.0.7-1 package works, UCX and ULFM are built in, and MPI jobs run.
#
# Run as root in a throwaway Ubuntu container that has NOT run the build:
#
#   docker run --rm -v "$PWD:/w" -w /w ubuntu:22.04 \
#       .github/scripts/tt-verify-ulfm-deb.sh dist/openmpi-ulfm_5.0.7-2_amd64.deb
#
# There is no RDMA device in CI, so UCX is exercised over shared memory only.
# Whether RoCE works is a check for a host with the NIC.

set -euo pipefail

# The package the fleet runs today. A build of plain "openmpi-ulfm" must
# upgrade it in place. Set UPGRADE_FROM_URL to an empty string to skip.
UPGRADE_FROM_URL="${UPGRADE_FROM_URL-https://github.com/tenstorrent/ompi/releases/download/v5.0.7/openmpi-ulfm_5.0.7-1_amd64.deb}"
UPGRADE_FROM_SHA256="${UPGRADE_FROM_SHA256-954e872d9105e8bf8c31368ff7a5db8670a3d549e2e7eb1ab6072cffcae7984d}"
UPGRADE_FROM_VERSION="${UPGRADE_FROM_VERSION-5.0.7-1}"

die() {
    echo "E: $*" >&2
    exit 1
}

[[ $# -eq 1 ]] || die "usage: $0 <package.deb>"
[[ ${EUID} -eq 0 ]] || die "run as root, in a throwaway container"
DEB="$(realpath "$1")"
[[ -f "${DEB}" ]] || die "no such file: $1"

PKG="$(dpkg-deb -f "${DEB}" Package)"
VERSION="$(dpkg-deb -f "${DEB}" Version)"
PREFIX="$(dpkg-deb -c "${DEB}" | awk '{print $6}' | sed -n 's|^\./\(opt/openmpi-[^/]*-ulfm\)/$|/\1|p')"
[[ "${PREFIX}" =~ ^/opt/openmpi-[^/[:space:]]+-ulfm$ ]] || die "cannot find one /opt/openmpi-<tag>-ulfm prefix in ${DEB}"
TAG="${PREFIX#/opt/openmpi-}"
TAG="${TAG%-ulfm}"
if [[ "${PKG}" == "openmpi-ulfm" ]]; then
    LAUNCHER_LINK="/usr/local/bin/mpirun-ulfm"
else
    LAUNCHER_LINK="/usr/local/bin/mpirun-ulfm-${TAG}"
fi
echo "==> Verifying ${PKG} ${VERSION} (prefix ${PREFIX}, launcher ${LAUNCHER_LINK})"

[[ ! -e "${PREFIX}" ]] || die "${PREFIX} already exists: run this where the package was not built"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
# gcc to compile the probe; an ssh client because mpirun looks for one even
# when every rank is local.
apt-get install -y --no-install-recommends ca-certificates curl gcc libc6-dev openssh-client

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# ---------------------------------------------------------------------------
# 1. Install, as an upgrade of the published package where that applies
# ---------------------------------------------------------------------------
if [[ "${PKG}" == "openmpi-ulfm" && -n "${UPGRADE_FROM_URL}" ]]; then
    echo "==> Installing the published ${UPGRADE_FROM_VERSION} package first"
    curl -fsSL --retry 3 -o "${WORK}/baseline.deb" "${UPGRADE_FROM_URL}"
    echo "${UPGRADE_FROM_SHA256}  ${WORK}/baseline.deb" | sha256sum -c -
    apt-get install -y --no-install-recommends "${WORK}/baseline.deb"
    [[ "$(dpkg-query -W -f='${Version}' "${PKG}")" == "${UPGRADE_FROM_VERSION}" ]] \
        || die "the baseline package did not install as ${UPGRADE_FROM_VERSION}"
fi

echo "==> Installing ${DEB}"
apt-get install -y --no-install-recommends "${DEB}"
[[ "$(dpkg-query -W -f='${Version}' "${PKG}")" == "${VERSION}" ]] \
    || die "${PKG} is at $(dpkg-query -W -f='${Version}' "${PKG}"), expected ${VERSION}"

# ---------------------------------------------------------------------------
# 2. Layout
# ---------------------------------------------------------------------------
echo "==> Checking the installed layout"
[[ "$(readlink -f "${LAUNCHER_LINK}")" == "$(readlink -f "${PREFIX}/bin/mpirun")" ]] \
    || die "${LAUNCHER_LINK} does not resolve to ${PREFIX}/bin/mpirun"

# What tt-metal needs from the prefix: the launcher and its daemon, the PMIx
# tool header tt-run-rank builds against, and UCX next to libmpi.
for path in bin/mpirun bin/prted bin/mpicc bin/ompi_info bin/ucx_info include/mpi.h include/pmix_tool.h; do
    [[ -e "${PREFIX}/${path}" ]] || die "${PREFIX}/${path} is missing"
done
for lib in libmpi.so.40 libucp.so.0; do
    [[ -e "${PREFIX}/lib/${lib}" ]] || die "${PREFIX}/lib/${lib} is missing"
done
# The verbs transport: without it UCX runs, but never over RDMA.
compgen -G "${PREFIX}/lib/ucx/libuct_ib.so*" > /dev/null || die "${PREFIX}/lib/ucx/libuct_ib.so* is missing"

# Every shared library the package's binaries need must resolve on a clean
# host, with no LD_LIBRARY_PATH. (ldd fails on static executables; skip them.)
UNRESOLVED="$(
    find "${PREFIX}/bin" "${PREFIX}/lib" -type f \
        -exec sh -c '[ "$(head -c 4 "$1" | tail -c 3)" = ELF ]' _ {} \; -print \
        | while read -r elf; do
            { ldd "${elf}" 2>/dev/null || true; } | sed -n "s|^\(.*\) => not found.*|${elf}:\1|p"
        done
)"
[[ -z "${UNRESOLVED}" ]] || die "unresolved shared libraries: ${UNRESOLVED}"

# ---------------------------------------------------------------------------
# 3. Build configuration
# ---------------------------------------------------------------------------
echo "==> Checking the build configuration"
"${PREFIX}/bin/ucx_info" -v
# Captured first, not piped: grep -q closing the pipe early would fail the
# pipeline under pipefail.
OMPI_INFO_PARSABLE="$("${PREFIX}/bin/ompi_info" --parsable)"
OMPI_INFO_TEXT="$("${PREFIX}/bin/ompi_info")"
grep -q '^mca:pml:ucx:' <<<"${OMPI_INFO_PARSABLE}" || die "pml/ucx is not built in"
grep -q '^mca:osc:ucx:' <<<"${OMPI_INFO_PARSABLE}" || die "osc/ucx is not built in"
grep -qi 'fault tolerance support: yes' <<<"${OMPI_INFO_TEXT}" || die "ULFM is not built in"
grep -qx 'pml = ob1' "${PREFIX}/etc/openmpi-mca-params.conf" \
    || die "the default PML is not pinned to ob1 in etc/openmpi-mca-params.conf"

# ---------------------------------------------------------------------------
# 4. MPI jobs
# ---------------------------------------------------------------------------
cat > "${WORK}/probe.c" <<'EOF'
#include <mpi.h>
#include <stdio.h>

/* Each rank sends its number around a ring and all ranks sum them. */
int main(int argc, char **argv)
{
    int rank, size, from_prev = -1, sum = -1;

    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);

    int next = (rank + 1) % size;
    int prev = (rank + size - 1) % size;
    MPI_Sendrecv(&rank, 1, MPI_INT, next, 0, &from_prev, 1, MPI_INT, prev, 0,
                 MPI_COMM_WORLD, MPI_STATUS_IGNORE);
    MPI_Allreduce(&rank, &sum, 1, MPI_INT, MPI_SUM, MPI_COMM_WORLD);

    int ok = from_prev == prev && sum == size * (size - 1) / 2;
    printf("probe rank %d of %d: %s\n", rank, size, ok ? "ok" : "FAILED");
    MPI_Finalize();
    return ok ? 0 : 1;
}
EOF
"${PREFIX}/bin/mpicc" -O2 -o "${WORK}/probe" "${WORK}/probe.c"

RANKS=2
run_case() {
    local name="$1"
    shift
    echo "==> MPI job: ${name}"
    local log="${WORK}/${name}.log"
    if ! "${LAUNCHER_LINK}" --allow-run-as-root --oversubscribe --bind-to none -np "${RANKS}" "$@" \
        "${WORK}/probe" > "${log}" 2>&1; then
        cat "${log}"
        die "MPI job '${name}' failed"
    fi
    cat "${log}"
    [[ "$(grep -c ': ok$' "${log}")" -eq "${RANKS}" ]] || die "MPI job '${name}': not every rank reported ok"
}

# The default transport, as jobs get it today.
run_case default
# UCX point-to-point. No RDMA device here, so over shared memory; the two
# pml_ucx settings stop Open MPI from skipping UCX for lack of one.
run_case ucx-shared-memory --mca pml ucx --mca pml_ucx_tls any --mca pml_ucx_devices any -x UCX_TLS=sm,self
# ULFM, which only runs over ob1.
run_case ulfm --with-ft ulfm

echo "==> ${PKG} ${VERSION}: all checks passed"
