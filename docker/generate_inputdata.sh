#!/bin/bash
set -Eeuo pipefail

# Generates the input data bundle baked into docker/Dockerfile.data, then
# builds and pushes that image (see docker/README.md's "Input data image"
# section). Runs natively on the host -- no container needed. CIME's core
# scripts (create_newcase, case.setup, check_input_data) have zero Python
# dependencies (see setup.py), and only need a config_machines.xml
# defining the "docker" machine (normally supplied by the CI image's
# /root/.cime) plus the svn/wget/git CLIs that a real download needs.
# svn is provisioned via a small local pixi env (docker/inputdata-env/)
# since it's the one tool least likely to already be installed; wget and
# git are assumed present.
#
# This must be run from a network that can actually reach the input data
# servers (NERSC's portal, LCRC, the CGD SVN mirror) -- notably NOT a
# GitHub Actions runner, which cannot reach portal.nersc.gov (see
# docker/README.md).
#
# Usage (from this repo's checkout, which must be the "cime" submodule of
# a full checkout of the model named by CIME_MODEL, "e3sm" by default):
#
#   ./docker/generate_inputdata.sh              # generate, build, push
#   ./docker/generate_inputdata.sh --skip-push  # generate only
#
# The image holds the data for both models, whose input files differ. Generate
# CESM's first, into the E3SM checkout, so that the E3SM run builds an image
# with both:
#
#   <cesm>/cime$ CIME_MODEL=cesm OUT_DIR=<e3sm>/cime/docker/inputdata \
#                    ./docker/generate_inputdata.sh --skip-push
#   <e3sm>/cime$ ./docker/generate_inputdata.sh
#
# Populates docker/inputdata/ (default; override with OUT_DIR) with every
# file needed to:
#   - run the cime_developer test suite (CIME.get_tests._CIME_TESTS),
#     across every unique grid/compset pair it uses (E3SM), or the grid/compset
#     pairs that CIME/tests/test_sys_*.py use (CESM)
#   - run infrastructure system tests that are not part of cime_developer
#   - run tools/mapping/gen_domain_files/test_gen_domain.sh
#
# Unit tests (CIME/tests/test_unit_*.py) are not included: they mock all
# network/server access and do not read real input data.
#
# The pushed tag comes from INPUTDATA_VERSION, not "latest": CI reads that
# same file to know which tag to pull, so bump it in the same PR as any
# change to the data (e.g. cime_developer's test list changing), keeping
# the reference CI uses explicit and reviewable instead of a mutable tag
# that could silently go stale.

SKIP_PUSH=0
[[ "${1:-}" == "--skip-push" ]] && SKIP_PUSH=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CIME_ROOT="${CIME_ROOT:-${SCRIPT_DIR}/..}"
OUT_DIR="${OUT_DIR:-${SCRIPT_DIR}/inputdata}"
CASES_DIR="${CASES_DIR:-$(mktemp -d)}"

mkdir -p "$OUT_DIR" "$CASES_DIR"

# svn is the one tool here unlikely to already be on PATH; provision it
# via a small local pixi env rather than requiring root/apt.
if ! command -v svn >/dev/null 2>&1; then
    echo "svn not found on PATH; installing via docker/inputdata-env (pixi)..."
    (cd "${SCRIPT_DIR}/inputdata-env" && pixi install --frozen)
    export PATH="${SCRIPT_DIR}/inputdata-env/.pixi/envs/default/bin:${PATH}"
fi
for tool in svn wget git python3 docker; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "ERROR: required tool '$tool' not found on PATH." >&2
        exit 1
    }
done

# config_machines.xml defining the "docker" machine used by all of these
# cases; normally supplied by the CI image's /root/.cime, not present in
# a bare model checkout.
export CIME_MODEL="${CIME_MODEL:-e3sm}"
MACHINES_DIR="$(mktemp -d)"
case "$CIME_MODEL" in
    e3sm)
        machines_file="config_machines.v2.xml"
        newcase_args=()
        ;;
    # CESM's schema rejects the v2 file. config_machines.v3.xml has only the
    # hostname match, the machine's settings are in this one.
    cesm)
        machines_file="docker/config_machines.xml"
        # CESM refuses grid and compset pairs that are not scientifically tested
        newcase_args=(--run-unsupported)
        # CESM's preview_namelists reads the ESMF version from this file, and
        # nothing else, so a real ESMF is not needed.
        if [[ -z "${ESMFMKFILE:-}" ]]; then
            export ESMFMKFILE="${MACHINES_DIR}/esmf.mk"
            printf 'ESMF_VERSION_MAJOR=8\nESMF_VERSION_MINOR=9\n' > "$ESMFMKFILE"
        fi
        ;;
    *)
        echo "ERROR: CIME_MODEL must be 'e3sm' or 'cesm', got '${CIME_MODEL}'." >&2
        exit 1
        ;;
esac
cp "${SCRIPT_DIR}/.cime/${machines_file}" "${MACHINES_DIR}/config_machines.xml"

# Env vars config_machines.xml's "docker" entry expects, normally set by
# docker/entrypoint.sh's activate_pixi_env()/compute_container_cores().
# LD_LIBRARY_PATH/PKG_CONFIG_PATH only need to be *defined* (referenced
# via $ENV{...}), not point anywhere meaningful, since we're not
# compiling/linking anything here -- these are all data-only compsets.
export DOCKER_MAX_TASKS="${DOCKER_MAX_TASKS:-$(nproc)}"
export LD_LIBRARY_PATH="${LD_LIBRARY_PATH:-}"
export PKG_CONFIG_PATH="${PKG_CONFIG_PATH:-}"

git config --global user.name "data-gen" 2>/dev/null || true
git config --global user.email "data-gen@example.com" 2>/dev/null || true
git config --global --add safe.directory "*" 2>/dev/null || true

if [[ "$CIME_MODEL" == "cesm" ]]; then
    # The pairs with input data that CIME/tests/test_sys_*.py run for CESM.
    # CESM cannot create some of cime_developer's, such as ADESP.
    pairs="f09_g16|A
f09_g16|X
f19_f19|A
f19_g16|A
f19_g16|X
f45_g37|A
ne30_g16|A"
else
    # Derive the unique (grid, compset) pairs actually used by cime_developer,
    # so this script tracks that test list automatically instead of duplicating
    # it here.
    pairs="$(
    cd "$CIME_ROOT" && python3 -c "
from CIME.get_tests import _CIME_TESTS
pairs = sorted({(t.split('.')[1], t.split('.')[2]) for t in _CIME_TESTS['cime_developer']['tests']})
for grid, compset in pairs:
    print('{}|{}'.format(grid, compset))
"
)"
fi

cd "$CIME_ROOT/scripts"

while IFS='|' read -r grid compset; do
    casename="${CASES_DIR}/${grid}_${compset}"
    echo "=== Creating case: grid=${grid} compset=${compset} ==="
    rm -rf "$casename"
    python3 ./create_newcase --case "$casename" --res "$grid" --compset "$compset" \
        --machine docker --extra-machines-dir "$MACHINES_DIR" -i "$OUT_DIR" \
        ${newcase_args[@]+"${newcase_args[@]}"}

    pushd "$casename" >/dev/null
    python3 ./case.setup
    # check_input_data reads the file lists that this writes. case.setup also
    # writes them for E3SM, but not for CESM.
    python3 ./preview_namelists
    echo "--- Downloading input data for ${grid}/${compset} ---"
    python3 ./check_input_data --download
    popd >/dev/null
done <<< "$pairs"

echo "=== Downloading gen_domain grid data ==="
mkdir -p "$OUT_DIR/cpl/gridmaps/oQU240" "$OUT_DIR/share/domains"
gen_domain_files=(
    "cpl/gridmaps/oQU240/map_oQU240_to_ne4np4_aave.160614.nc"
    "share/domains/domain.ocn.ne4np4_oQU240.160614.nc"
    "share/domains/domain.lnd.ne4np4_oQU240.160614.nc"
)
for f in "${gen_domain_files[@]}"; do
    dest="$OUT_DIR/$f"
    [[ -s "$dest" ]] && continue
    # Download directly into the destination. Remove a failed or empty
    # result and stop rather than allowing Dockerfile.data's COPY to bundle
    # an unusable input file into the image.
    if ! wget -q -O "$dest" "https://portal.nersc.gov/project/e3sm/inputdata/$f"; then
        echo "ERROR: Failed to download $f" >&2
        rm -f "$dest"
        exit 1
    fi
    if [[ ! -s "$dest" ]]; then
        echo "ERROR: Downloaded $f but the result is empty" >&2
        rm -f "$dest"
        exit 1
    fi
done

# Infrastructure tests are not all represented in cime_developer. Keep their
# input data explicit so the CI image remains self-contained; GitHub runners
# cannot reach portal.nersc.gov after the image is extracted.
additional_inputdata=(
    "lnd/clm2/mappingdata/maps/1.9x2.5/map_0.5x0.5_nomask_to_1.9x2.5_nomask_aave_da_c120709.nc"
)
for f in "${additional_inputdata[@]}"; do
    dest="$OUT_DIR/$f"
    [[ -s "$dest" ]] && continue
    echo "--- Downloading additional test input data: $f ---"
    mkdir -p "$(dirname "$dest")"
    if ! wget -q -O "$dest" "https://portal.nersc.gov/project/e3sm/inputdata/$f"; then
        echo "ERROR: Failed to download $f" >&2
        rm -f "$dest"
        exit 1
    fi
    if [[ ! -s "$dest" ]]; then
        echo "ERROR: Downloaded $f but the result is empty" >&2
        rm -f "$dest"
        exit 1
    fi
done

rm -rf "$MACHINES_DIR"

echo "=== Generated ==="
du -sh "$OUT_DIR"
find "$OUT_DIR" -type f | wc -l

if [[ "$SKIP_PUSH" -eq 1 ]]; then
    echo "--skip-push given; not building/pushing an image."
    exit 0
fi

VERSION="$(<"${SCRIPT_DIR}/INPUTDATA_VERSION")"
IMAGE="ghcr.io/esmci/cime-inputdata:v${VERSION}"

echo "=== Building ${IMAGE} ==="
docker build -f "${SCRIPT_DIR}/Dockerfile.data" -t "$IMAGE" "$SCRIPT_DIR"

echo "=== Pushing ${IMAGE} ==="
docker push "$IMAGE"

echo "Done: ${IMAGE}"
