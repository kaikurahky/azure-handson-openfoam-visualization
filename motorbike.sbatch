#!/bin/bash
#SBATCH --job-name=motorbike
#SBATCH --nodes=1
#SBATCH --ntasks=8
#SBATCH --cpus-per-task=1
#SBATCH --time=02:00:00
#SBATCH --output=results/slurm-%j.out
set -eo pipefail
source "${FOAM_BASHRC:?Set FOAM_BASHRC}" WM_COMPILER=Gcc WM_MPLIB=OPENMPI \
  WM_PRECISION_OPTION=DP WM_LABEL_SIZE=32 WM_COMPILE_OPTION=Opt
set -u
export OMP_NUM_THREADS=1
cd "$SLURM_SUBMIT_DIR"
case_dir="$PWD/runs/$SLURM_JOB_ID"
test ! -e "$case_dir"
mkdir -p "$case_dir"
cp -a "$FOAM_TUTORIALS/incompressible/simpleFoam/motorBike/." "$case_dir/"
cd "$case_dir"
mkdir -p constant/triSurface
cp "$FOAM_TUTORIALS/resources/geometry/motorBike.obj.gz" constant/triSurface/
foamDictionary system/decomposeParDict -entry numberOfSubdomains -set "$SLURM_NTASKS"
foamDictionary system/decomposeParDict -entry method -set scotch
surfaceFeatureExtract > log.surfaceFeatureExtract 2>&1
blockMesh > log.blockMesh 2>&1
snappyHexMesh -overwrite > log.snappyHexMesh 2>&1
topoSet > log.topoSet 2>&1
cp -a 0.orig 0
checkMesh -constant > log.checkMesh 2>&1
grep -q "Mesh OK" log.checkMesh
decomposePar > log.decomposePar 2>&1
mpirun -np "$SLURM_NTASKS" --bind-to core potentialFoam -parallel -writephi > log.potentialFoam 2>&1
/usr/bin/time -f '%e' -o solver-seconds.txt \
    mpirun -np "$SLURM_NTASKS" --bind-to core simpleFoam -parallel > log.simpleFoam 2>&1
reconstructPar -latestTime > log.reconstructPar 2>&1
touch motorBike.foam
