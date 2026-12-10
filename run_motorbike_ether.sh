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

# htc の計算ノード2台に各8 MPIランクを割り当て、ノード間は Ethernet の TCP を使う。
# ここでは通信方式だけを選び、解析は sbatch を実行したディレクトリの共通スクリプトに任せる。
set -eo pipefail
export MOTORBIKE_TRANSPORT=ether
source "${SLURM_SUBMIT_DIR:?Submit from the tutorial directory}/motorbike-common.sh"
