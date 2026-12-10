#!/bin/bash
#SBATCH --job-name=motorbike-ib
#SBATCH --partition=hpc
#SBATCH --nodes=2
#SBATCH --ntasks=128
#SBATCH --ntasks-per-node=64
#SBATCH --cpus-per-task=1
#SBATCH --hint=nomultithread
#SBATCH --exclusive
#SBATCH --time=02:00:00
#SBATCH --output=results/slurm-%j.out

# hpc の HBv3 2台に各64 MPIランクを割り当て、ノード間は InfiniBand を使う。
# ここでは通信方式だけを選び、解析は sbatch を実行したディレクトリの共通スクリプトに任せる。
set -eo pipefail
export MOTORBIKE_TRANSPORT=ib
source "${SLURM_SUBMIT_DIR:?Submit from the tutorial directory}/motorbike-common.sh"