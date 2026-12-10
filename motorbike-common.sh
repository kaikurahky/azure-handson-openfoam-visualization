#!/bin/bash
set -eo pipefail
# OpenFOAM v2312 can return nonzero from optional setup steps.
set +e
source "${FOAM_BASHRC:?Set FOAM_BASHRC}" WM_COMPILER=Gcc WM_MPLIB=OPENMPI \
    WM_PRECISION_OPTION=DP WM_LABEL_SIZE=32 WM_COMPILE_OPTION=Opt
foam_rc=$?
set -e
if (( foam_rc != 0 )); then
    printf 'OpenFOAM initialization failed: exit %s\n' "$foam_rc" >&2
    exit "$foam_rc"
fi
set -u
export OMP_NUM_THREADS=1
if [[ "$WM_MPLIB" != OPENMPI || "$(command -v mpirun)" != "$MPI_ARCH_PATH/bin/mpirun" ]]; then
    echo "Expected the ThirdParty Open MPI used to build OpenFOAM" >&2
    exit 1
fi
if ! mpirun --version | grep -Eq 'Open MPI[^0-9]*4\.'; then
    echo "These jobs require Slurm-aware Open MPI 4.x; use the MPI used to build OpenFOAM" >&2
    exit 1
fi
case "$MOTORBIKE_TRANSPORT" in
    ib) per_node=64 ;;
    ether) per_node=8 ;;
    *) echo "Unknown MotorBike transport" >&2; exit 1 ;;
esac
if (( SLURM_JOB_NUM_NODES != 2 || SLURM_NTASKS != 2 * per_node )); then
    echo "Require two nodes and $per_node MPI ranks per node" >&2
    exit 1
fi
mpi_args=(--prefix "$MPI_ARCH_PATH" -x OPAL_PREFIX
    --mca ras slurm --mca plm slurm
    -np "$SLURM_NTASKS" --map-by "ppr:$per_node:node" --bind-to core
    --report-bindings --display-map --mca coll_hcoll_enable 0)
if [[ "$MOTORBIKE_TRANSPORT" == ib ]]; then
    : "${UCX_NET_DEVICES:?Set an active InfiniBand device:port, for example mlx5_ib0:1}"
    if [[ ! "$UCX_NET_DEVICES" =~ ^[[:alnum:]_]+:[1-9][0-9]*$ ]]; then
        echo "UCX_NET_DEVICES must name one InfiniBand device:port" >&2
        exit 1
    fi
    export UCX_TLS=rc,sm,self UCX_LOG_LEVEL=info
    mpi_args+=(--mca pml ucx -x UCX_TLS -x UCX_NET_DEVICES -x UCX_LOG_LEVEL)
else
    : "${ETH_IFACE:?Set the compute-node private Ethernet interface, for example eth0}"
    if [[ ! "$ETH_IFACE" =~ ^[[:alnum:]_.-]+$ ]]; then
        echo "ETH_IFACE must be one interface name" >&2
        exit 1
    fi
    mpi_args+=(--mca pml ob1 --mca btl "self,vader,tcp"
        --mca btl_tcp_if_include "$ETH_IFACE" --mca oob_tcp_if_include "$ETH_IFACE")
fi
cd "$SLURM_SUBMIT_DIR"
case_dir="$PWD/runs/$SLURM_JOB_ID"
if [[ -e "$case_dir" ]]; then
    echo "Case already exists: $case_dir; preserve it and submit a new job" >&2
    exit 1
fi
mkdir -p "$case_dir"
cd "$case_dir"
export MOTORBIKE_CASE_DIR="$case_dir"
# shellcheck disable=SC2016 # Expanded by the shell on each allocated node.
srun --nodes=2 --ntasks=2 --ntasks-per-node=1 --cpus-per-task=1 --label bash -c '
    set -o pipefail
    set +e
    source "$FOAM_BASHRC" WM_COMPILER=Gcc WM_MPLIB=OPENMPI \
        WM_PRECISION_OPTION=DP WM_LABEL_SIZE=32 WM_COMPILE_OPTION=Opt
    foam_rc=$?
    set -eu
    if (( foam_rc != 0 )); then
        printf "OpenFOAM initialization failed: exit %s\n" "$foam_rc" >&2
        exit "$foam_rc"
    fi
    if [[ "$WM_MPLIB" != OPENMPI || "$(command -v mpirun)" != "$MPI_ARCH_PATH/bin/mpirun" ]]; then
        echo "Expected shared ThirdParty Open MPI on this node" >&2
        exit 1
    fi
    hostname
    if [[ ! -w "$MOTORBIKE_CASE_DIR" ]]; then
        echo "Shared case directory is not writable: $MOTORBIKE_CASE_DIR" >&2
        exit 1
    fi
    command -v simpleFoam
    mpirun --version
    for component in ras plm; do
        if ! ompi_info --param "$component" slurm | grep -q "MCA $component: slurm"; then
            echo "Missing Open MPI Slurm component: $component" >&2
            exit 1
        fi
    done
    if [[ "$MOTORBIKE_TRANSPORT" == ib ]]; then
        info=$(ibv_devinfo -d "${UCX_NET_DEVICES%:*}" -i "${UCX_NET_DEVICES##*:}")
        printf "%s\n" "$info"
        if ! grep -Eq "state:[[:space:]]+PORT_ACTIVE" <<< "$info" ||
           ! grep -Eq "link_layer:[[:space:]]+InfiniBand" <<< "$info"; then
            echo "Selected port is not active InfiniBand" >&2
            exit 1
        fi
        if ! ompi_info --param pml ucx | grep -q "MCA pml: ucx"; then
            echo "Missing Open MPI UCX PML" >&2
            exit 1
        fi
        ucx_info -d
    else
        ip -4 addr show dev "$ETH_IFACE"
        if ! ip -o -4 addr show dev "$ETH_IFACE" scope global | grep -q "inet "; then
            echo "Selected Ethernet interface has no global IPv4 address" >&2
            exit 1
        fi
        if ! ompi_info --param btl tcp | grep -q "MCA btl: tcp"; then
            echo "Missing Open MPI TCP BTL" >&2
            exit 1
        fi
    fi
    ' > log.network-preflight 2>&1
{
    printf 'transport=%s\nnodes=%s\nranks=%s\n' \
        "$MOTORBIKE_TRANSPORT" "$SLURM_JOB_NUM_NODES" "$SLURM_NTASKS"
    printf 'MPI arguments: '; printf '%q ' "${mpi_args[@]}"; printf '\n'
    if [[ "$MOTORBIKE_TRANSPORT" == ib ]]; then
        printf 'UCX_TLS=%s\nUCX_NET_DEVICES=%s\n' "$UCX_TLS" "$UCX_NET_DEVICES"
    else
        printf 'ETH_IFACE=%s\n' "$ETH_IFACE"
    fi
    mpirun --version
} > mpi-environment.txt
mpirun "${mpi_args[@]}" hostname > log.mpi-hosts 2>&1
cp -a "$FOAM_TUTORIALS/incompressible/simpleFoam/motorBike/." "$case_dir/"
if [[ ! -e system/decomposeParDict ]]; then
    if [[ ! -r system/decomposeParDict.6 ]]; then
        echo "MotorBike case is missing system/decomposeParDict and its v2312 template system/decomposeParDict.6" >&2
        exit 1
    fi
    cp -- system/decomposeParDict.6 system/decomposeParDict
fi
mkdir -p constant/triSurface
cp "$FOAM_TUTORIALS/resources/geometry/motorBike.obj.gz" constant/triSurface/
foamDictionary system/decomposeParDict -entry numberOfSubdomains -set "$SLURM_NTASKS"
foamDictionary system/decomposeParDict -entry method -set scotch
surfaceFeatureExtract > log.surfaceFeatureExtract 2>&1
blockMesh > log.blockMesh 2>&1
foamDictionary system/snappyHexMeshDict \
    -entry meshQualityControls/maxBoundarySkewness -set 4
snappyHexMesh -overwrite > log.snappyHexMesh 2>&1
topoSet > log.topoSet 2>&1
mkdir -p 0
cp -a 0.orig/. 0/
if ! checkMesh -constant > log.checkMesh 2>&1 || ! grep -q 'Mesh OK' log.checkMesh; then
    printf 'Mesh quality check failed; see %s/log.checkMesh\n' "$case_dir" >&2
    exit 1
fi
decomposePar > log.decomposePar 2>&1
mpirun "${mpi_args[@]}" potentialFoam -parallel -writephi > log.potentialFoam 2>&1
/usr/bin/time -f '%e' -o solver-seconds.txt \
    mpirun "${mpi_args[@]}" simpleFoam -parallel > log.simpleFoam 2>&1
grep -q '^End' log.simpleFoam
reconstructPar -latestTime > log.reconstructPar 2>&1
touch motorBike.foam