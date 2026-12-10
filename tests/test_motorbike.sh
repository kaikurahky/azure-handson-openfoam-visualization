#!/bin/bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
mkdir -p "$temp/bin" "$temp/tutorials/incompressible/simpleFoam/motorBike/0.orig" \
    "$temp/tutorials/incompressible/simpleFoam/motorBike/system" \
    "$temp/tutorials/resources/geometry" "$temp/results"
touch "$temp/tutorials/resources/geometry/motorBike.obj.gz"
printf 'numberOfSubdomains 6;\nmethod hierarchical;\n' \
    > "$temp/tutorials/incompressible/simpleFoam/motorBike/system/decomposeParDict.6"
touch "$temp/tutorials/incompressible/simpleFoam/motorBike/system/snappyHexMeshDict"
touch "$temp/tutorials/incompressible/simpleFoam/motorBike/0.orig/U"
cp "$root/motorbike-common.sh" "$temp/"
printf 'export FOAM_TUTORIALS=%q\n' "$temp/tutorials" > "$temp/bashrc"
printf 'export MPI_ARCH_PATH=%q\n' "$temp" >> "$temp/bashrc"
cat >> "$temp/bashrc" <<'ENV'
if [[ "${MOCK_FOAM_FAIL:-0}" == 1 ]]; then
    return 17
fi
if [[ "$*" != "WM_COMPILER=Gcc WM_MPLIB=OPENMPI WM_PRECISION_OPTION=DP WM_LABEL_SIZE=32 WM_COMPILE_OPTION=Opt" ]]; then
    echo "Missing explicit ThirdParty MPI settings" >&2
    return 1
fi
optional_foam_setup() { return 1; }
optional_foam_setup
export WM_MPLIB=OPENMPI OPAL_PREFIX="$MPI_ARCH_PATH"
printf 'source OPENMPI\n' >> "$MOCK_TRACE"
ENV
cat > "$temp/bin/mock" <<'MOCK'
#!/bin/bash
set -euo pipefail
name=${0##*/}
printf '%s' "$name" >> "$MOCK_TRACE"
printf ' <%s>' "$@" >> "$MOCK_TRACE"
printf '\n' >> "$MOCK_TRACE"
case "$name" in
    mpirun)
        if [[ "$1" == --version ]]; then
            echo 'mpirun (Open MPI) 4.1.6'
        elif [[ " $* " == *' hostname '* ]]; then
            echo node-a; echo node-b
        elif [[ " $* " == *' simpleFoam '* ]]; then
            echo End
        fi
        ;;
    srun)
        while [[ "$1" != bash ]]; do shift; done
        "$@"
        "$@"
        ;;
    ibv_devinfo)
        if [[ "${MOCK_BAD_IB:-0}" == 1 ]]; then
            printf 'state: PORT_DOWN\nlink_layer: Ethernet\n'
        else
            printf 'state: PORT_ACTIVE\nlink_layer: InfiniBand\n'
        fi
        ;;
    ip)
        if [[ "${MOCK_BAD_ETH:-0}" == 0 ]]; then
            echo '2: eth0 inet 10.0.0.4/24 scope global eth0'
        fi
        ;;
    ompi_info)
        if [[ "${MOCK_MISSING_COMPONENT:-}" != "$2:$3" ]]; then
            printf 'MCA %s: %s (MCA v2.1.0)\n' "$2" "$3"
        fi
        ;;
    checkMesh)
        if [[ "${MOCK_BAD_MESH:-0}" == 1 ]]; then
            echo 'Failed 1 mesh checks.'
        else
            echo 'Mesh OK.'
        fi
        ;;
    foamDictionary) test -f "$1" ;;
    snappyHexMesh)
        mkdir -p 0
        touch 0/cellLevel
        ;;
    decomposePar) test -f 0/U && test -f 0/cellLevel ;;
    *) : ;;
esac
MOCK
chmod +x "$temp/bin/mock"
for command in mpirun srun ibv_devinfo ip ompi_info ucx_info simpleFoam \
    foamDictionary surfaceFeatureExtract blockMesh snappyHexMesh topoSet \
    checkMesh decomposePar reconstructPar; do
    ln -s mock "$temp/bin/$command"
done
export PATH="$temp/bin:$PATH" SLURM_SUBMIT_DIR="$temp" FOAM_BASHRC="$temp/bashrc"
export SLURM_JOB_NUM_NODES=2 UCX_NET_DEVICES=mlx5_ib0:1 ETH_IFACE=eth0
export MOCK_TRACE="$temp/trace"
for mode in ib ether; do
    if [[ "$mode" == ib ]]; then
        export SLURM_NTASKS=128 SLURM_JOB_ID=101
        per_node=64
    else
        export SLURM_NTASKS=16 SLURM_JOB_ID=102
        per_node=8
    fi
    : > "$MOCK_TRACE"
    if [[ "$mode" == ether ]]; then
        env -u UCX_NET_DEVICES -u UCX_TLS -u UCX_LOG_LEVEL bash "$root/run_motorbike_ether.sh"
    else
        bash "$root/run_motorbike_ib.sh"
    fi
    case_dir="$temp/runs/$SLURM_JOB_ID"
    test -f "$case_dir/motorBike.foam"
    grep -qx End "$case_dir/log.simpleFoam"
    grep -q '^reconstructPar <-latestTime>$' "$MOCK_TRACE"
    grep -q "<numberOfSubdomains> <-set> <$SLURM_NTASKS>" "$MOCK_TRACE"
    grep -B 1 '^snappyHexMesh ' "$MOCK_TRACE" |
        grep -Fx 'foamDictionary <system/snappyHexMeshDict> <-entry> <meshQualityControls/maxBoundarySkewness> <-set> <4>' > /dev/null
    grep -q "<ppr:$per_node:node>" "$MOCK_TRACE"
    test "$(grep -c '^source OPENMPI$' "$MOCK_TRACE")" -eq 3
    test "$(grep -c '^mpirun <--prefix>' "$MOCK_TRACE")" -eq 3
    grep -q "<--prefix> <$temp> <-x> <OPAL_PREFIX>" "$MOCK_TRACE"
    grep -q '<ras> <slurm> <--mca> <plm> <slurm>' "$MOCK_TRACE"
    if [[ "$mode" == ib ]]; then
        grep -q '<pml> <ucx>' "$MOCK_TRACE"
        grep -q '<UCX_TLS>' "$MOCK_TRACE"
        grep -q '^UCX_TLS=rc,sm,self$' "$temp/runs/$SLURM_JOB_ID/mpi-environment.txt"
    else
        grep -q '<pml> <ob1>' "$MOCK_TRACE"
        grep -q '<btl> <self,vader,tcp>' "$MOCK_TRACE"
        grep -q '<btl_tcp_if_include> <eth0>' "$MOCK_TRACE"
        grep -q '<oob_tcp_if_include> <eth0>' "$MOCK_TRACE"
        if grep -Eq '^(ibv_devinfo|ucx_info)( |$)|<pml> <ucx>' "$MOCK_TRACE"; then
            echo "Ethernet run used InfiniBand/UCX" >&2; exit 1
        fi
    fi
    if bash "$root/run_motorbike_$mode.sh" > "$temp/duplicate.log" 2>&1; then
        echo "Duplicate run was not rejected" >&2; exit 1
    fi
done
SLURM_NTASKS=128 SLURM_JOB_ID=failed-init MOCK_FOAM_FAIL=1 \
    bash "$root/run_motorbike_ib.sh" > "$temp/failed-init.log" 2>&1 && {
        echo "Failed OpenFOAM initialization was accepted" >&2; exit 1
    }
grep -q '^OpenFOAM initialization failed: exit 17$' "$temp/failed-init.log"
test ! -e "$temp/runs/failed-init"
: > "$MOCK_TRACE"
if SLURM_NTASKS=128 SLURM_JOB_ID=failed-mesh MOCK_BAD_MESH=1 \
    bash "$root/run_motorbike_ib.sh" > "$temp/failed-mesh.log" 2>&1; then
    echo "Failed mesh quality check was accepted" >&2; exit 1
fi
grep -q 'Mesh quality check failed; see .*/runs/failed-mesh/log.checkMesh' "$temp/failed-mesh.log"
if grep -q '^decomposePar' "$MOCK_TRACE"; then
    echo "Decomposition started after failed mesh quality check" >&2; exit 1
fi
for component in ras:slurm plm:slurm pml:ucx btl:tcp; do
    export MOCK_MISSING_COMPONENT="$component"
    export SLURM_JOB_ID="missing-${component/:/-}"
    if [[ "$component" == btl:tcp ]]; then
        mode=ether
        export SLURM_NTASKS=16
    else
        mode=ib
        export SLURM_NTASKS=128
    fi
    : > "$MOCK_TRACE"
    if bash "$root/run_motorbike_$mode.sh" > "$temp/missing-component.log" 2>&1; then
        echo "Missing MPI component was not rejected: $component" >&2; exit 1
    fi
    if grep -q '^mpirun <--prefix>' "$MOCK_TRACE"; then
        echo "MPI launched after failed component preflight" >&2; exit 1
    fi
done
unset MOCK_MISSING_COMPONENT
export SLURM_NTASKS=128 SLURM_JOB_ID=103 MOCK_BAD_IB=1
: > "$MOCK_TRACE"
if bash "$root/run_motorbike_ib.sh" > "$temp/bad-ib.log" 2>&1; then
    echo "Inactive/non-IB port was not rejected" >&2; exit 1
fi
if grep -q '^decomposePar' "$MOCK_TRACE"; then
    echo "Decomposition started after failed IB preflight" >&2; exit 1
fi
export SLURM_NTASKS=16 SLURM_JOB_ID=104 MOCK_BAD_ETH=1
: > "$MOCK_TRACE"
if bash "$root/run_motorbike_ether.sh" > "$temp/bad-ether.log" 2>&1; then
    echo "Missing Ethernet IPv4 was not rejected" >&2; exit 1
fi
if grep -q '^decomposePar' "$MOCK_TRACE"; then
    echo "Decomposition started after failed Ethernet preflight" >&2; exit 1
fi
export SLURM_NTASKS=8 SLURM_JOB_ID=105
if bash "$root/run_motorbike_ether.sh" > "$temp/bad-topology.log" 2>&1; then
    echo "Wrong rank count was not rejected" >&2; exit 1
fi
grep -q '^#SBATCH --partition=hpc$' "$root/run_motorbike_ib.sh"
grep -q '^#SBATCH --ntasks=128$' "$root/run_motorbike_ib.sh"
grep -q '^#SBATCH --ntasks-per-node=64$' "$root/run_motorbike_ib.sh"
grep -q '^#SBATCH --partition=htc$' "$root/run_motorbike_ether.sh"
grep -q '^#SBATCH --ntasks=16$' "$root/run_motorbike_ether.sh"
grep -q '^#SBATCH --ntasks-per-node=8$' "$root/run_motorbike_ether.sh"
echo 'PASS: both pipelines, transports, topology, preflight failures and duplicate protection (mock Slurm/MPI/OpenFOAM)'