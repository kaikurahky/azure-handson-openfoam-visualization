#!/bin/bash
#SBATCH --job-name=motorbike-ether
#SBATCH --partition=htc
#SBATCH --nodes=2
#SBATCH --ntasks=16
#SBATCH --ntasks-per-node=8
#SBATCH --cpus-per-task=1
#SBATCH --hint=nomultithread
#SBATCH --exclusive
#SBATCH --time=02:00:00
#SBATCH --output=results/slurm-%j.out
set -eo pipefail
export MOTORBIKE_TRANSPORT=ether
source "${SLURM_SUBMIT_DIR:?Submit from the tutorial directory}/motorbike-common.sh"
