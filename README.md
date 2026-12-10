# Azure HPC で OpenFOAM / MotorBike の解析/可視化を実施
## はじめに

自動車や製造業における設計開発業務では、HPC を用いて流体解析や構造解析を行うシナリオが結構多くあります。オンプレミス環境で自社が保有する計算環境で解析を行うケースに加えて、クラウド（ここではMicrosoft Azure）でクラスタ環境を調達し解析を行うケースも多くみられます。今回は、Microsoft Azure上で、Slurmスケジューラを搭載した HPC クラスタを構築し、流体解析アプリ OpenFOAM を用いて解析を実行し、結果を可視化するまでの手順を紹介しています。

本記事では以下の内容をカバーしています。

- Microsoft Azure 上に CycleCloud で Ubuntuベースでの Slurm クラスタを展開する。
- OpenFOAM ソースと関連ライブラリをダウンロードし、コンパイルする。
- CycleCloud の`Single VM`で作ったLinux可視化サーバ上でParaView Serverをコンパイルし、ANFにインストールする。
- Slurm クラスタを使ってMotorBikeを解析（InfiniBand HDR と Ethernet経由）し、Windows 11のParaViewクライアントから可視化サーバへ接続し、解析結果を可視化。


前提とするクラスタ環境は以下の表の通りです。
<p align="center">
<img src="images/img_system_overview.jpg">
<em>図: Azureで利用するCycleCloudサーバ、Slurmクラスタ、可視化サーバの構成</em>
</p>


CycleCloudサーバの構築およびCycleCloudサーバからのSlurmクラスタ展開についてはAzure CycleCloud の公開Docsもしくは以下の記事を参考にして下さい。但し、以下の記事ではヘッドノード、計算ノードOSが、AlmaLinux 8.10 HPC になっているので、CycleCloudサーバの管理ポータルで、ヘッドノード、計算ノードOSを指定する部分「5. Slurm クラスタの展開」のパートでは、今回 Ubuntu 22.04 HPC での構築になるので、ヘッドノード、計算ノードの OS 指定画面にて `microsoft-dsvm:ubuntu-hpc:2204:latest`  を使用して下さい。

- [Azure CycleCloud で Slurm クラスタを展開/活用](https://zenn.dev/kaikurahky/articles/5252f707f38e2f)
- [Azure CycleCloud 公式Docs](https://learn.microsoft.com/ja-jp/azure/cyclecloud/?view=cyclecloud-8)

| 項目 | 使用する環境 |
|---|---|
| Azure CycleCloud | **v8.8.1** |
| CycleCloud SlurmProject | **4.0.12**（Slurm本体のバージョンとは別） |
| スケジューラノードのOS URN | `microsoft-dsvm:ubuntu-hpc:2204:latest` |
| 計算ノードのOSイメージ | ベースは `microsoft-dsvm:ubuntu-hpc:2204:latest`。今回のHBv3の検証では、`aznfs` を事前に組み込んだ Azure Compute Gallery のカスタムイメージを使用（第4-1節） |
| 可視化サーバ | CycleCloudの`Single VM`テンプレート、OS URNは`microsoft-dsvm:ubuntu-hpc:2204:latest` |
| 可視化クライアント | Windows 64 bit、ParaView 5.11.2 |
| ビルド、InfiniBand解析用の計算ノード | HB120rs_v3（HBv3）、`hpc` partition |

※`latest`は更新される指定です。同じURNでも作成時期によってHPC-XやUCXの版、配置先が変わるため、各ノードの実際の構成を確認します。以下のHPC-Xパスは今回のHBv3で確認された例で、将来のすべての`latest`で同じになる保証はありません。

> 本文は **Ubuntu 22.04 LTS / x86_64 / GCC / ThirdParty版OpenMPI 4.1.2** の手順例です。OpenFOAM付属のThirdPartyからOpenMPIもコンパイルしてANFへインストールするので、計算ノードにOpenMPIがインストールされてなくても大丈夫です。ただし、今回InfiniBand搭載機として使うHBv3 VMでは、通信の土台となるUCX, RDMAドライバーと、既存Slurmの実行環境は各ノードに必要なので、既存クラスタがある場合、その環境のOS、ドライバーをこの記事のために置き換えないでください。

## 解析の実行にあたり、何を、どこで、誰が行うのか

この回では、**バイクの周りの空気の流れを計算し、解析した流れ場の結果を色付きの図で見ること**までを実施します。そこに至るまでの作業の流れを大きく分けると、次の順番になります。

```text
共有の保存場所を準備する（Azure NetApp Files - ANF）
    ↓
並列計算の通信ソフトを作る（ThirdPartyのOpenMPIなど）
    ↓
計算するソフトを作る（流体解析アプリ OpenFOAM）
    ↓
可視化専用VMを作る（ParaView Server）
    ↓
Slurmクラスタへ解析ジョブを投入（バイクの周りの空気を計算）
    ↓
Windows 11のParaViewクライアントから可視化サーバへ接続し、結果確認
```

| 作業 | 実施場所 | 誰の権限？ |
|---|---|---|
| NFSクライアントやコンパイラなどのOSパッケージ導入 | 対象の各VM／ノードイメージ | 管理者。第3、4章の`sudo`付きコマンド |
| ANFのマウント設定、共有フォルダーの所有権設定 | 対象の各VMと共有ストレージ | 管理者 |
| 保存先の指定、ソース取得 | 同じANFを使える作業端末／ビルドノード | 一般ユーザー |
| OpenFOAMのコンパイル | 確保した計算ノード、または専用ビルドVM | 一般ユーザー |
| ParaView Serverのコンパイル、インストール | Single VMで作ったLinux可視化サーバ | 一般ユーザー |
| ジョブの投入、状態確認 | ヘッドノード（ログイン用ノード） | 一般ユーザー |
| 結果の読み込み、表示 | Linux可視化サーバで処理し、Windows版ParaViewで操作、表示 | 一般ユーザー |


共有サーバーでは、自分にsudo権限がなければ管理者へOSの準備を依頼します。コンパイルが権限エラーになったときも、**sudoを足すのではなく、保存先が自分に書き込める場所かを確認**します。

1、2章は「何を解析で計算しているか」、第3、4章は「準備」、第5、6章は「OpenFOAMを使った解析環境を作る手順」、第7、8章は「解析ジョブの実行と表示」です。コマンドはブロックごとに実行し、エラーが出たら次へ進まないで下さい。`<...>` は説明用の仮の値なので、実環境の値に置き換えて下さい。

## 1. OpenFOAM は何をするソフトウェア？

大雑把に一言でいってしまうと「空気や水の流れを計算するシミュレーションソフトウェア」と考えて下さい。今回は、実物のバイクに風を当てた時験の風の流れをシミュレーションして調べます。このような流体解析を計算機を用いて行う事を、数値流体力学 Computational Fluid Dynamics といい、CFDと呼ばれています。CFD では、空気の流れを実物の風洞だけで調べる代わりに、計算領域を小さな **セル（メッシュ）** に分け、質量保存や運動量保存などの現象方程式を HPC のような高速な計算機を用いて解いていきます。（この回では、有限体積法により各セルの速度 `U` と圧力 `p` を計算。解析対象に応じて選ぶ計算プログラムが **solver**。`simpleFoam` は定常、非圧縮の乱流解析に使う solver になります。）

OpenFOAM は CAD、solver、画像表示を一つの GUI で操作する製品ではありません。まず、解きたい問題を定義した入力ファイルを編集し、メッシュ生成、解析、後処理のコマンドを順に実行していきます。一方、**ParaView は計算結果を読む可視化ソフトウェア**であり、OpenFOAM での計算後に結果をグラフィカルに表示して確認することができます。

| 用語 | 意味 |
|---|---|
| 形状 | バイクとライダーの表面を表す `motorBike.obj.gz` |
| メッシュ | 形状の周囲の空気を小さなセルに分けたもの |
| 境界条件 | 流入口、出口、地面、バイク表面などで与える条件 |
| 初期場 | 反復計算を始める時点の `U`、`p`、乱流量 |
| 残差 | 離散化した方程式をどの程度満たしているかを示す数値的指標 |
| 後流 | バイクの下流側に形成される、速度の低下や流れの変化がある領域 |

## 2. （参考情報）MotorBike で何を計算するか 

本章は今回 OpenFOAM で、何を解くかの説明になるので、興味なければスキップして頂いて構いません。

### 2-1. バイクに対する空気の流れ

実物のバイクに風を当てる実験を、コンピュータの中で行うイメージです。今回は「バイクの前で空気がせき止められる場所」「横を速く流れる場所」「後ろで流れが変わる場所」を調べます。但し、今回は解析を単純にするため、バイクとライダーを固定し、前から空気を流すという、仮想的な風洞を考えます。**20 m/s（72 km/h）** の相対風速で、バイク周囲の平均的な速度と圧力、後流を調べます。

```mermaid
flowchart LR
    In["流入口 x=-5 m / U=(20,0,0) m/s"] --> Bike["固定されたバイク、ライダー"]
    Bike --> Wake["後流"]
    Wake --> Out["流出口 x=15 m / p=0"]
    Ground["地面も U=(20,0,0) m/s"]
```

### 2-2. 公式 OpenFOAM v2312 ケースの条件

以下の表は今回の解析実験の設定で興味があれば参考情報としてご覧下さい。まずは **空気の速さは20 m/s、バイクは固定、周りの空気を小さな区画に分けて計算する**、の3点だけ押さえればokです。値は既に用意されている公式例を使います。 また、今回のジョブは分割数を128または16に変更しますが（ジョブ実行時の並列数に合わせるため）物理条件は変更しません。

| 項目 | 設定 | 意味 |
|---|---|---|
| solver | `simpleFoam` | 時間変化ではなく、定常的な流れを反復して求める |
| 流体 | Newtonian、`nu=1.5e-05` m²/s | 空気を想定した動粘性係数。密度一定の非圧縮モデル |
| 流入速度 | `(20 0 0)` m/s | x 方向に20 m/s |
| 乱流 | RAS、`kOmegaSST` | 乱流の平均的な影響をモデル化。細かな渦をすべて直接解く計算ではない |
| 初期、流入乱流量 | `k=0.24` m²/s²、`omega=1.78` s⁻¹ | 乱れのエネルギーとその時間スケールに関係する量 |
| バイク、ライダー表面 | `noSlip` | 固定された表面の速度は0 |
| 地面 `lowerWall` | 速度 `(20 0 0)` m/s | バイクから見た移動地面を表現。静止した風洞床ではない |
| 側面、上面 | `U` は `slip` | 壁面を通過せず、接線方向には滑れる外側境界 |
| 流出口 | `p=0`、`U` は `inletOutlet` | 圧力の基準を出口に置く。通常の流出と逆流時で速度の扱いが変わる |
| 背景領域 | x: −5～15、y: −4～4、z: 0～8 m | バイクの周囲に置く20×8×8 mの空気領域 |
| 背景メッシュ | `20×8×8` セル | 初期の粗いメッシュ。最終セル数は `snappyHexMesh` 後に測定する |
| 計算終了 | `endTime=500`、`deltaT=1` | この定常 solver では500反復。500秒の走行シミュレーションではない |
| 結果保存 | `writeInterval=100` | 100反復ごとに書き出す |

### 2-3. 入力となるケースのファイル構成

```text
motorBike/
├── 0.orig/                 初期場、境界条件（ジョブ中に 0/ へコピー）
│   └── include/initialConditions
├── constant/
│   ├── transportProperties 動粘性係数
│   ├── turbulenceProperties 乱流モデル
│   └── triSurface/         形状（ジョブで配置）
└── system/
    ├── blockMeshDict       背景メッシュ
    ├── snappyHexMeshDict   形状に合わせたメッシュ生成
    ├── decomposeParDict    並列分割
    ├── fvSchemes           離散化方法
    ├── fvSolution          方程式の解法、反復設定
    └── controlDict         solver、終了反復、出力設定
```

## 3. ANF の共有領域を準備する

### 3-1. ANF を使う理由と前提

ANF は Azure のマネージドファイルサービスです。NFS ボリュームを Linux マスターノード、計算ノードからマウントし、同じソース、実行ファイル、結果を複数 VM からアクセスできるようになります。

- Azure Portal の ANF アカウント → capacity pool → NFS ボリュームを用意。既存ボリュームがあれば再利用。
- ANF の委任サブネット、VM からの接続性、NFS 用の通信、export policy を管理者に確認。
- export policy は必要なクライアントの IP / サブネットに限定し、作業ユーザーに必要な読み書きを許可。
- build node、計算ノード、Linux 可視化 VM で、同じボリュームを **同じ `/anf`** にマウント。
- 以下は既存 **NFSv4.1 ボリューム**の例。NFSv4.1 ボリュームには Portal の該当手順を使い、`vers=4.1` を明示。ボリュームの種類を変更しないで下さい。

### 3-2. マウントと確認

今回は CycleCloud サーバで Slurm クラスタを構成する際に、以下のように外部共有ファイルサーバの指定項目にて、ANF のマウントポイントを指定します。

<p align="center">
<img src="images/img_cc_storage_mountpoint1.jpg">
<em>図: CycleCloudサーバで、Slurm クラスタからマウントする外部ストレージの指定画面</em>
</p>


### 3-3. ディレクトリと書き込み権限

次のブロックを、以降の作業で使うターミナルで実行します。**標準の保存先でよければ、そのままで問題ありません。変更したい場合は、実行前に`APP_ROOT`などの右辺を書き換えます。**

```bash
export ANF_MOUNT=/anf
export APP_ROOT="$ANF_MOUNT/apps"
export OPENFOAM_ROOT="$APP_ROOT/openfoam"
export PV_VERSION=5.11.2
export PARAVIEW_HOME="$APP_ROOT/paraview/$PV_VERSION-osmesa"
export HPC_WORK="$ANF_MOUNT/work/$USER"

mountpoint -q "$ANF_MOUNT"
mkdir -p "$OPENFOAM_ROOT" "$PARAVIEW_HOME" \
  "$HPC_WORK/downloads" "$HPC_WORK/src" "$HPC_WORK/build" "$HPC_WORK/logs"
test -w "$OPENFOAM_ROOT"
test -w "$PARAVIEW_HOME"
test -w "$HPC_WORK"
printf 'OpenFOAM配置先: %s\nParaView配置先: %s\n作業場所: %s\n' \
  "$OPENFOAM_ROOT" "$PARAVIEW_HOME" "$HPC_WORK"
```

| 変数 | 意味 | 標準例 |
|---|---|---|
| `ANF_MOUNT` | ANFの入口。実際にマウントした場所 | `/anf` |
| `APP_ROOT` | アプリをまとめて置く親フォルダー | `/anf/apps` |
| `OPENFOAM_ROOT` | OpenFOAMとThirdPartyを展開する親フォルダー | `/anf/apps/openfoam` |
| `PARAVIEW_HOME` | 完成したParaView Serverを配置する最終フォルダー | `/anf/apps/paraview/5.11.2-osmesa` |
| `HPC_WORK` | ダウンロード、一時的なビルド、ログ、解析結果を置く自分用の場所 | `/anf/work/<自分のユーザー名>` |

たとえば「自分専用のアプリ置き場を`/anf/users/<ユーザー名>/apps`にしたい」なら、上のブロックの`APP_ROOT`の行を次へ**置き換えてから、ブロック全体を実行**します。

```bash
export APP_ROOT="$ANF_MOUNT/users/$USER/apps"
```

するとOpenFOAMはその下の`openfoam/OpenFOAM-v2312`、ParaView Serverは`paraview/5.11.2-osmesa`へ置かれます。ソフトごとに別の場所を使うなら、同じブロック内の`OPENFOAM_ROOT`と`PARAVIEW_HOME`を、それぞれ管理者と合意した絶対パスに置き換えます。

**変数は自動で連動し続ける設定ではありません。** `APP_ROOT`を後から変更しても、設定済みの`OPENFOAM_ROOT`は変わりません。変更時は上から設定し直します。別のターミナルや再ログイン後も、このブロックを**自分が選んだ同じ値で**実行し直してください。`export`は子プロセスへ値を渡しますが、別のターミナルへ永久保存するものではありません。

`$HOME/apps`のような場所も、自分が書き込めれば利用できます。ただし、**そのホームが全計算ノード、可視化VMから同じパスで見えるとは限りません**。共有されていない場所へ入れた場合、この後のクラスタ利用手順のままでは動きません。本記事ではANF上の絶対パスを推奨します。

```text
/anf/
├── apps/
│   ├── openfoam/
│   │   ├── OpenFOAM-v2312/  ソースとビルド済み bin / lib
│   │   └── ThirdParty-v2312/ 関連ライブラリ
│   └── paraview/5.11.2-osmesa/  ParaView Serverの bin / lib
└── work/<user>/
    ├── downloads/          ダウンロードしたアーカイブ
    ├── src/                ParaView ソース
    ├── build/              ParaView ビルド用
    ├── logs/               ビルドログ
    └── case01-openfoam-motorbike/  ケース、解析結果
```

## 4. ビルド環境と計算ノードの準備

### 4-1. ビルド用リソースの確保

#### Slurmでビルド用のHBv3を確保する

**一般ユーザーが Slurm クラスタのヘッドノードで実行します。** ヘッドノードはジョブの受付のような場所です。重いコンパイルをそこで始めず、実際に作業する計算ノードをSlurmへお願いします。専用ビルドVMを使う場合はSlurmの確保操作を省略し、そのVMで以下の保存先設定、依存パッケージ確認を行います。

今回の OpenFOAM のビルド作業は、InfiniBandを使う実行環境に合わせ、**HB120rs_v3（HBv3）が起動する`hpc` partitionで1台、16 CPU、256 GB、8時間**を要求します。`hpc` パーテーションがこのVMに対応していることを管理者と確認してください。

また、InfiniBand機器自体はコンパイルの必須条件ではなく、UCXの開発ファイルがあればEthernetのみのノードでもUCX対応MPIを作れます。今回は実行先と同じHBv3で作ります。**ビルドは1台で十分で、実際の OpenFOAM のジョブ実行では、HBv3 x 2台で、ノード間InfiniBand通信を用いて、第7章で確認**します。HBv3でも、次節のUCX開発ファイルの準備は必要です。

まず、Slurm ヘッドノードで以下を実行します。

```bash
sinfo -o "%P %a %D %c %m"
srun --verbose \
  --partition=hpc --nodes=1 --ntasks=1 \
  --cpus-per-task=16 --mem=256G --time=08:00:00 \
  --pty bash --noprofile --norc
```

#### 計算ノードへ移動できたら、保存先を設定し直す

**ここからは、確保した計算ノードのbashで実行します。** 最初に`hostname`で移動先を確認してください。

`export`した変数は通常Slurmへ引き継がれ、`--noprofile --norc`も引き継いだ変数を消す指定ではありません。ただし、別端末での再開やSlurmの環境引き継ぎ設定の違いに備え、**保存先をここで明示的に設定し直し、計算ノードからのマウントと書き込みを確認**します。

**次の値は標準例です。第3-3節で選んだ値と必ず揃えてください。** 例えば実際の配置が`/stg01/apps/ubuntu/OpenFOAM`なら、`ANF_MOUNT=/stg01`、`APP_ROOT="$ANF_MOUNT/apps/ubuntu"`、`OPENFOAM_ROOT="$APP_ROOT/OpenFOAM"`へ変更します。標準例で上書きして別の場所に作らないよう注意して下さい。

```bash
hostname
set -eo pipefail
export ANF_MOUNT=/anf
export APP_ROOT="$ANF_MOUNT/apps"
export OPENFOAM_ROOT="$APP_ROOT/openfoam"
export PV_VERSION=5.11.2
export PARAVIEW_HOME="$APP_ROOT/paraview/$PV_VERSION-osmesa"
export HPC_WORK="$ANF_MOUNT/work/$USER"
mountpoint -q "$ANF_MOUNT"
mkdir -p "$OPENFOAM_ROOT" "$PARAVIEW_HOME" \
  "$HPC_WORK/downloads" "$HPC_WORK/src" "$HPC_WORK/build" "$HPC_WORK/logs"
test -w "$OPENFOAM_ROOT"
test -w "$PARAVIEW_HOME"
test -w "$HPC_WORK"
printf 'OpenFOAM配置先: %s\nParaView配置先: %s\n作業場所: %s\n' \
  "$OPENFOAM_ROOT" "$PARAVIEW_HOME" "$HPC_WORK"
export BUILD_JOBS=8
export WM_NCOMPPROCS="$BUILD_JOBS"
```

`set -e`は失敗時に止める設定、`pipefail`はログを`tee`で保存しても失敗を見逃さない設定です。対話シェルも失敗時に終了する場合があるため、ヘッドノードへ戻ったら再確保してこの設定から再開します。`set -u`はOpenFOAMの初期化には使いません。`BUILD_JOBS`と`WM_NCOMPPROCS`はコンパイルを最大8並列に制限する指定で、後の流体解析の並列数とは別です。

#### ビルド作業が終わった後の HBv3 の片付け方法：通常は自動停止/自動削除、必要なときだけ手動停止

通常はアイドル時間が5分経過すると計算ノードは自動停止されます。もし相応の時間が経過しても計算ノードが自動停止/自動削除されない場合は、以下の方法で停止処理を行って下さい。

| 状況 | 対応 |
|---|---|
| ジョブのためにHBv3が起動し始めた | ノードを削除せず、第7-6節のコマンドで起動とジョブ状態を確認 |
| ジョブが終わり、急いで止める必要がない | Slurmの自動停止が有効なら、5分のアイドル時間の経過を待つ |
| 空いているノードを手動で止めたい | 管理者が対象ノードにジョブがないことを確認し、Slurmから`power down`を実行する。通常は`force`不要 |
| 起動失敗したVMが残り、Slurm経由で止められない | 管理者が**CycleCloudのGUIで対象ノード1台だけ**を終了し、その後Slurm側の状態も確認 |

CycleCloudサーバの管理GUIでの計算ノード終了処理は、Slurm経由で止められないときの選択肢です。**Azure PortalからVMやスケールセットを直接削除するのは、通常の片付けには使いません。** 既存のSlurmクラスタ全体も終了しません。起動失敗を調査するときは、停止、削除や再投入の前に第7-6節の情報を確認してみて下さい。

Slurm経由での停止が必要と管理者が判断した場合は、**ヘッドノード（管理操作ができるSlurm scheduler上）**で次を行います。CycleCloudとSlurmの電源管理連携が設定済みであることが前提です。ノード名は例なので、実際の対象**1台だけ**へ置き換えます。

**① 対象ノードのジョブ状態を確認し、取り消す必要があるものを取り消す**

```bash
scontrol show node Slurm-ubuntu01-hpc-1
squeue -w Slurm-ubuntu01-hpc-1 -o "%.18i %.12P %.12T %.30N %R"
```

`squeue`の表示には他の利用者のジョブが含まれる場合があります。自分の不要ジョブ、または所有者と管理者が取消しを承認したジョブだけを対象にします。`<対象のジョブID>`を実際の番号へ置き換えて、必要な場合だけ実行します。

```bash
scancel <対象のジョブID>
```

起動待ちのジョブはノードがまだ割り当てられず、`squeue -w`に出ないこともあります。`squeue -u "$USER"`と`scontrol show job <対象のジョブID>`でも失敗した対話ジョブを確認し、不要なら取り消します。**`scancel`はジョブの取消しであり、VMの即時停止を保証するコマンドではありません。**

**② 残すべきジョブがないことを確認し、通常の停止を要求する**

```bash
squeue -w Slurm-ubuntu01-hpc-1 -o "%.18i %.12P %.12T %.30N %R"
scontrol show node Slurm-ubuntu01-hpc-1
```

ジョブが終了していること、他の利用者の処理や予約に影響しないことを管理者が確認してから実行します。一般ユーザーに権限がなければ管理者へ依頼してください。

```bash
sudo -A /usr/bin/scontrol power down Slurm-ubuntu01-hpc-1
```

`force`は通常使いません。通常の停止が進まない場合も自動的に付けず、管理者が原因と影響を確認して判断します。**`force`は対象ノード上のジョブを強制終了させ得ます。** ワイルドカードやpartition全体を指定しないでください。`/usr/bin/scontrol`がない環境では、管理者が実際の配置先を確認します。

**③ 停止処理の完了を確認**

```bash
scontrol show node Slurm-ubuntu01-hpc-1
sinfo -N -p hpc -o "%N %T %E"
```

停止は非同期です。`POWERING_DOWN`から`POWERED_DOWN`、または版に応じた`idle~`などの省電力状態への遷移と`Reason`を確認します。Slurm連携がCycleCloudへ停止要求を渡しますが、**VMの停止、削除の実処理は連携設定に依存します**。Slurmのノード定義が残っても異常とは限りません。`scontrol delete`はSlurmのノード定義を消す操作で、VMの停止とは別です。待っても完了しない場合は、管理者にschedulerの`slurmctld`、CycleCloud連携ログとVMの実状態を確認してもらいます。CycleCloudのGUIで終了した場合も、上の2コマンドでSlurm側の状態を確認します。待機ジョブが残っていると再起動される場合もあります。

正常に計算ノードへ接続できている場合は、この停止操作は不要です。そのまま次節へ進んでください。

### 4-2. OS の依存パッケージ

**OpenFOAMビルド用のOS準備です。ここでOpenFOAM本体やOpenMPIは入れません。** OpenMPIは第5章でThirdPartyから作ります。ParaView Serverの依存パッケージは第6章で可視化サーバに入れます。

まず、確保したビルドノードで既存パッケージを確認し、不足分だけ管理者へ導入を依頼します。以下のapt操作は管理者向けのUbuntuでの導入例です。**ヘッドノードへ戻って実行するものではありません。** 管理者は計算ノードのイメージ／起動時構成にも反映し、新しく起動する各ノードにも揃えます。今の1台へ手動導入しただけでは、他のノードや作り直したVMに引き継がれません。イメージへの事前導入が済んでいる場合は確認だけで構いません。

```bash
sudo -A apt-get update
sudo -A apt-get install -y \
  build-essential flex bison git curl ca-certificates rsync time \
  zlib1g-dev libreadline-dev libboost-system-dev libboost-thread-dev \
  libgmp-dev libmpfr-dev libfftw3-dev \
  pkg-config cmake

gcc --version
g++ --version
cmake --version
```

この段階で`mpirun: command not found`でも問題ありません。`openmpi-bin`や`libopenmpi-dev`を追加する手順ではありません。別のMPI moduleを読み込んでいる場合は、管理者と確認して解除し、今回作るMPIと混ぜないでください。

#### InfiniBandのために確認するもの

MPIは「並列計算の担当者同士をつなぐミドルウェア」、UCXは「高速な通信を実際に行う部品」、RDMAドライバーは「InfiniBand機器を動かす土台」です。**ThirdPartyにOpenMPIのソースがあっても、UCXやドライバーまで自動で用意されるわけではありません。**

| 対象 | 必要な準備 |
|---|---|
| ビルドノード | UCXの開発用ヘッダー、ライブラリ、`pkg-config`。UCX版を実行ノードと合わせる |
| HBv3の計算ノード | 既存HPCイメージに適合するRDMAドライバー、UCX実行時ライブラリ、`ibv_devinfo`、`ucx_info` |
| F8asv7の計算ノード、MPIを起動するヘッドノード | 同じMPIを読み込めるUCXなどの実行時ライブラリ。InfiniBand機器自体は不要 |
| ビルド、計算ノード | 既存クラスタと同じSlurmクライアント設定。`srun`が動くこと |

Ubuntu標準のUCXを使う構成なら、パッケージ名の例は`libucx-dev`、`libucx0`、`ucx-utils`、`libibverbs-dev`、`ibverbs-utils`です。ただし、**Azure HPCイメージやベンダー提供UCX／RDMAを使うクラスタへ、この一覧をそのままaptで追加しないでください。** 管理者に、既存ドライバーと整合する開発パッケージをイメージへ用意してもらいます。ANFにMPIを置いても、各VMの依存ライブラリは自動で揃いません。

本手順は、**Slurmで確保した2台を`mpirun`が既存の`srun`で起動する構成**です。OpenMPI 4.1.2のこのSlurm連携のために、別のSlurm本体、`libslurm-dev`、PMI／PMIx開発パッケージをaptで追加する必要はありません。`srun simpleFoam -parallel`で直接MPIを起動する方式ではなく、既存SlurmのPMI設定も変更しません。

#### 今回のUbuntu HPCイメージでUCXの配置先を指定する

**確保したHBv3のビルドノード上で、一般ユーザー**が実行します。今回のイメージではHPC-Xに同梱されたUCXを使います。まず配置先を確認します。

```bash
cat /opt/azurehpc/component_versions.txt
find /opt -maxdepth 6 -name ucx_info -print
```

今回確認された通常版の実行ファイルは次の場所です。

```text
/opt/hpcx-v2.25.1-gcc-doca_ofed-ubuntu22.04-cuda13-x86_64/ucx/bin/ucx_info
```

同じHPC-Xの下に`ucx/mt/bin`、`ucx/prof/bin`、`ucx/debug/bin`も表示されますが、**本手順ではこれらではなく、`ucx/bin`の通常版を選びます。** `UCX_PREFIX`は`bin`を含めないUCXの親ディレクトリ、`UCX_LIBDIR`はその下の`lib`です。

```bash
export UCX_PREFIX="/opt/hpcx-v2.25.1-gcc-doca_ofed-ubuntu22.04-cuda13-x86_64/ucx"
export UCX_LIBDIR="$UCX_PREFIX/lib"
test -r "$UCX_PREFIX/include/ucp/api/ucp.h"
test -r "$UCX_LIBDIR/libucp.so"
printf 'UCX_PREFIX=%s\nUCX_LIBDIR=%s\n' "$UCX_PREFIX" "$UCX_LIBDIR"
"$UCX_PREFIX/bin/ucx_info" -v
ldd "$UCX_LIBDIR/libucp.so"
export PATH="$UCX_PREFIX/bin:$PATH"
command -v srun
srun --version
```

2つの`test`は何も表示されず成功すれば正常です。UCXのバージョンが表示され、`ldd`に`not found`がないことを確認してから進みます。上のパスが存在しなければ`find`の結果に合わせて設定し直し、推測で進めません。**今回の環境では`UCX_PREFIX=/usr`、`UCX_LIBDIR=/usr/lib/x86_64-linux-gnu`へ戻さないでください。** それらはUbuntu標準パッケージ版UCXを使う別構成の例です。

使うのはHPC-Xの**UCX部分だけ**です。`module load mpi/hpcx`や`hpcx_load`でHPC-XのMPI全体を読み込む必要はありません。ThirdPartyで作るMPIと混ぜず、UCXをaptで追加する必要もありません。ヘッダーやライブラリがなければ管理者へ確認します。

上のUCX変数は第5章まで引き継ぎます。`--noprofile --norc`では起動設定やmoduleを自動で読まないため、このビルドノードで明示的に確認、設定します。独自配置では、UCXのライブラリを**全対象ノードの動的リンカーから解決できるようにする設定**も管理者へ依頼します。本手順ではOSのライブラリ検索設定で解決でき、`ucx_info`もPATH上にある構成を前提とします。ビルド端末だけに`LD_LIBRARY_PATH`を足して終わりにしないでください。

#### （参考情報） HBv3の初期化が`aznfs`で停止する時の対処

HBv3の計算ノードに `microsoft-dsvm:ubuntu-hpc:2204:latest` を直接指定したとき、起動時の `aznfs` 更新が途中で止まり、Slurmの初期設定が `dpkg was interrupted` で失敗することがあります。CycleCloudでは `Error [Software Configuration] (retrying)` と表示されます。この時点ではまだOpenFOAMのジョブは始まっていません。`dpkg was interrupted` だけでは原因パッケージは分からないので、`aznfs` が関係しているかは対象ノードの `/var/log/dpkg.log` と `/var/log/apt/term.log` で確認します。

**この環境では、`aznfs` を事前に組み込んだカスタムOSイメージを Azure Compute Gallery に登録し、HBv3の `hpc` ノード配列に指定したところ、ノードの初期化に成功しました。** 同じ事象が出る場合は、クラスタ管理者が次の順で対応します。

1. Ubuntu HPC 22.04をベースに、クラスタに参加していない専用のイメージ作成VMを用意します。そこで `aznfs` のインストールまたは更新を完了させ、`dpkg -s aznfs` が `Status: install ok installed` を示し、`dpkg --audit` が何も出力しないことを確認します。既存のSlurmノードやANFマウントを含むVMをそのままイメージ化しません。
2. 作成元VMを一般化し、Azure Compute GalleryにLinux x64、Gen2のイメージバージョンとして公開します。計算ノードを作るリージョンでそのバージョンを利用できることを確認します。
3. CycleCloudの **`hpc` ノード配列だけ**のOSイメージを変更します。テンプレートで指定する場合は、`ImageName` にGalleryの**イメージバージョンのリソースID**を設定します。schedulerやEthernet用の `htc` は変更しません。
4. 新しいHBv3をまず1台だけ起動し、CycleCloudの初期化が完了し、Slurmから `srun -p hpc -N 1 -n 1 -t 00:05:00 hostname` で実行できることを確認してから、ビルドや2台のジョブに進みます。## 5. OpenFOAM を ANF 上でコンパイルする

### 5-1. ソースをダウンロード、展開

公式 v2312 の配布元から OpenFOAM と ThirdParty を取得します。配布 URL は SourceForge のミラーへリダイレクトするため、`curl --location` が必要です。

```bash
cd "$HPC_WORK/downloads"
curl --fail --location --retry 3 \
  --output OpenFOAM-v2312.tgz \
  https://dl.openfoam.com/source/v2312/OpenFOAM-v2312.tgz
curl --fail --location --retry 3 \
  --output ThirdParty-v2312.tgz \
  https://dl.openfoam.com/source/v2312/ThirdParty-v2312.tgz

gzip -t OpenFOAM-v2312.tgz
gzip -t ThirdParty-v2312.tgz
sha256sum OpenFOAM-v2312.tgz ThirdParty-v2312.tgz \
  | tee "$HPC_WORK/logs/openfoam-source.sha256"

test ! -e "$OPENFOAM_ROOT/OpenFOAM-v2312"
test ! -e "$OPENFOAM_ROOT/ThirdParty-v2312"
tar -xzf OpenFOAM-v2312.tgz -C "$OPENFOAM_ROOT"
tar -xzf ThirdParty-v2312.tgz -C "$OPENFOAM_ROOT"
```

`curl`で圧縮ファイルを取得し、`gzip -t`で壊れていないか確認し、`tar`で展開します。`-C "$OPENFOAM_ROOT"`が展開先の指定です。`test ! -e`が失敗したら、そこにはすでにファイルがあります。削除や上書きはせず、別の保存先を選ぶか既存環境を確認して下さい。

### 5-2. ThirdPartyのOpenMPIを先に作り、その後OpenFOAMを作る

#### ① ThirdPartyを使う設定を読み込む

```bash
export FOAM_BASHRC="$OPENFOAM_ROOT/OpenFOAM-v2312/etc/bashrc"
source "$FOAM_BASHRC" WM_COMPILER=Gcc WM_MPLIB=OPENMPI \
  WM_PRECISION_OPTION=DP WM_LABEL_SIZE=32 WM_COMPILE_OPTION=Opt

printf 'OpenFOAM: %s\nThirdParty: %s\nMPI: %s\nOptions: %s\n' \
  "$WM_PROJECT_DIR" "$WM_THIRD_PARTY_DIR" "$WM_MPLIB" "$WM_OPTIONS"
printf 'MPIの配置先: %s\n' "$MPI_ARCH_PATH"
test "$WM_MPLIB" = OPENMPI
test "$FOAM_MPI" = openmpi-4.1.2
```

`WM_PROJECT_DIR`と`WM_THIRD_PARTY_DIR`が自分のANF上の展開先であることを確認します。標準では、MPIの配置先は次のようになります。**ソースの場所と完成品の場所は別です。**

```text
$OPENFOAM_ROOT/
├── OpenFOAM-v2312/                         OpenFOAMのソースと完成品
└── ThirdParty-v2312/
    ├── sources/openmpi/openmpi-4.1.2/      同梱されたMPIのソース
    ├── build/linux64Gcc/openmpi-4.1.2/     MPIのコンパイル作業領域
    └── platforms/linux64Gcc/openmpi-4.1.2/ MPIの完成品（MPI_ARCH_PATH）
```

例えば`OPENFOAM_ROOT=/stg01/apps/ubuntu/OpenFOAM`なら、この下に2つの兄弟ディレクトリを置きます。`MPI_ARCH_PATH`を手で別の場所へ書き換える必要はありません。環境の設定を優先するため、表示された実際の値を確認してください。

**Warningについて：**

- `No completions for .../platforms/.../bin [ignore if OpenFOAM is not yet compiled]`：まだOpenFOAMを作っていないための補完機能の警告です。初回のこの時点では問題ありません。
- `Warn: could not determine prefix for system-openmpi`：今回は出るべきではありません。`SYSTEMOPENMPI`を指定していないか確認し、上の`source`からやり直します。
- MPIをまだ作っていないので、ここで`mpirun`が見つからなくても構いません。次の②で作ります。

**新しい端末でも、上と同じ引数付きの`source`を使います。** 単に`export WM_MPLIB=OPENMPI`をしてから引数なしで`source`すると、本体の既定値や個人設定で戻ることがあります。付属ジョブも同じ引数を指定し、ビルド時と実行時のMPIを揃えます。

#### ② UCX、Slurm対応を指定してOpenMPIを作る

第4-2節のUCX変数を設定済みであることを確認します。**今回のMPIは2つのpartitionで共用するため、Ethernetのノードでビルドする場合もUCXの開発ファイルが必要**です。InfiniBand機器はコンパイル時には不要です。

```bash
: "${UCX_PREFIX:?第4-2節のUCX配置先を設定してください}"
: "${UCX_LIBDIR:?第4-2節のUCXライブラリ配置先を設定してください}"
test -r "$UCX_PREFIX/include/ucp/api/ucp.h"
test -r "$UCX_LIBDIR/libucp.so"
export WM_NCOMPPROCS="$BUILD_JOBS"
cd "$WM_THIRD_PARTY_DIR"
test -f sources/openmpi/openmpi-4.1.2/configure
test ! -e "$MPI_ARCH_PATH"
./makeOPENMPI -- \
  --with-ucx="$UCX_PREFIX" --with-ucx-libdir="$UCX_LIBDIR" \
  --with-slurm \
  2>&1 | tee "$HPC_WORK/logs/openmpi-build.log"
```

`makeOPENMPI`はThirdPartyに付属するビルドスクリプトです。`--`より後ろはOpenMPIの`configure`へ渡す追加設定です。`--with-ucx`はUCX対応、`--with-slurm`はSlurm連携を指定します。UCXが見つからない場合は停止させ、UCXなしのビルドを成功扱いにしません。画面に多数の行が出るので、終了を待ちます。

`test ! -e "$MPI_ARCH_PATH"`で止まった場合は、既存または途中まで作ったMPIがあります。**削除や`-force`での上書きはせず**、まず③で必要な機能を確認します。対応していれば再利用できます。非対応、不完全なら、ログを保存して、新しい`OPENFOAM_ROOT`に第5-1節から別環境を作ります。既存のOpenFOAMが使うMPIだけをその場で取り替えると、他のジョブも壊すおそれがあります。

付属スクリプトは既存MPIのライブラリがあるとビルドを省略します。**後からオプションを追加して同じコマンドを再実行するだけでは、UCX対応へ切り替わりません。** また、`makeOPENMPI`は再ビルド時に対象版の作業領域、配置先を作り直す処理を持つため、稼働中の共有環境では実行しないでください。

#### ③ MPIの完成品と対応機能を確認する

```bash
source "$FOAM_BASHRC" WM_COMPILER=Gcc WM_MPLIB=OPENMPI \
  WM_PRECISION_OPTION=DP WM_LABEL_SIZE=32 WM_COMPILE_OPTION=Opt
test "$(command -v mpirun)" = "$MPI_ARCH_PATH/bin/mpirun"
printf 'MPI_ARCH_PATH=%s\nOPAL_PREFIX=%s\n' "$MPI_ARCH_PATH" "$OPAL_PREFIX"
mpirun --version
mpicc --showme:command
ompi_info --param pml ucx | tee "$HPC_WORK/logs/mpi-pml-ucx.log"
grep -q 'MCA pml: ucx' "$HPC_WORK/logs/mpi-pml-ucx.log"
ompi_info --param ras slurm | tee "$HPC_WORK/logs/mpi-ras-slurm.log"
grep -q 'MCA ras: slurm' "$HPC_WORK/logs/mpi-ras-slurm.log"
ompi_info --param plm slurm | tee "$HPC_WORK/logs/mpi-plm-slurm.log"
grep -q 'MCA plm: slurm' "$HPC_WORK/logs/mpi-plm-slurm.log"
ompi_info --param btl tcp | tee "$HPC_WORK/logs/mpi-btl-tcp.log"
grep -q 'MCA btl: tcp' "$HPC_WORK/logs/mpi-btl-tcp.log"
ldd "$MPI_ARCH_PATH/bin/mpirun"
```

`mpirun`の場所がThirdParty配下、版が4.1.2であること、`ldd`に`not found`がないことを確認します。`ompi_info`では`MCA pml: ucx`（高速通信）、`MCA ras: slurm`（割り当て認識）、`MCA plm: slurm`（Slurmで起動）、`MCA btl: tcp`（Ethernet通信）が必要です。`grep`はその行がなければ失敗する確認で、失敗したら先へ進みません。**表示コマンドが終了したことだけで、対応済みと判断しないでください。**

`OPAL_PREFIX`は、ThirdPartyのMPIが自分の配置先を見つけるための変数です。引数付きの`source`で設定されます。MPIの実行ファイルだけをコピーしたり、環境を読まず直接起動したりしないでください。UCXプラグインの読み込みエラーがあれば、各ノードのUCX実行時ライブラリも確認します。実際のInfiniBand通信は第7章の2ノードジョブで確認します。

#### ④ OpenFOAM本体を作る

```bash
foamSystemCheck
cd "$WM_PROJECT_DIR"
./Allwmake -j "$BUILD_JOBS" \
  2>&1 | tee "$HPC_WORK/logs/openfoam-build.log"
```

`./Allwmake`がOpenFOAMの実行ファイルを作る命令です。画面にたくさんの行が表示されますが、途中で端末を閉じず、終了を待ちます。`DP`は倍精度、`Int32`は32 bitのセル番号、`Opt`は最適化ビルドです。独自のCPU専用フラグ`-march=native`は加えず、異なるCPUノード間の利用に注意します。

v2312のトップレベル`Allwmake`はThirdPartyのビルド処理も呼びます。ただし既存MPIの確認は主にライブラリの有無であり、UCX、Slurm対応を保証しません。そのため今回は先に②、③でMPIを作り、機能を確認しました。この段階ではParaViewを作らず、次章で独立して作ります。

OpenFOAM はソースツリーの `platforms/<WM_OPTIONS>/bin` と `lib` などへ生成する。このツリー自体を ANF に置くため、**別途 `sudo make install` は行わない**。ディレクトリを後から移動すると環境やライブラリパスが変わるので、完成後も同じ絶対パスで運用する。

**つまり、OpenFOAMのインストール先は「第5-1節でソースを展開した場所」です。** この手順では、ParaViewのような`CMAKE_INSTALL_PREFIX`は指定しません。たとえば`OPENFOAM_ROOT=/anf/team/apps/openfoam`なら、本体は`/anf/team/apps/openfoam/OpenFOAM-v2312`です。後から場所を変えたい場合は、元の共有環境を動かさず、新しい場所で別ビルドを作るのが安全です。

### 5-3. ビルド結果を検証

「コンパイルが終わった」と「実際に使える」は別です。以下では、使う版、コマンドの場所、必要なライブラリを確認します。`command -v`はコマンドの所在、`ldd`は起動時に必要なライブラリの一覧を表示します。

```bash
source "$FOAM_BASHRC" WM_COMPILER=Gcc WM_MPLIB=OPENMPI \
  WM_PRECISION_OPTION=DP WM_LABEL_SIZE=32 WM_COMPILE_OPTION=Opt
foamVersion
foamInstallationTest
for app in blockMesh surfaceFeatureExtract snappyHexMesh topoSet \
  checkMesh decomposePar potentialFoam simpleFoam reconstructPar foamDictionary
do
  command -v "$app"
done
simpleFoam -help
ldd "$(command -v simpleFoam)" | tee "$HPC_WORK/logs/simpleFoam-ldd.log"
```

v2312 の実行ファイルが ANF から選ばれていること、`ldd` に `not found` がないことを確認して下さい。ParaView 未設定など任意機能の警告と、solver / MPI ライブラリが見つからないエラーは区別して下さい。終了コードだけでなくビルドログにもエラーがないか確認しておいて下さい。

小さな公式ケースで実際に solver を動かしてみます。

```bash
SMOKE_CASE=$(mktemp -d "$HPC_WORK/pitzDaily.XXXXXX")
cp -a "$FOAM_TUTORIALS/incompressible/simpleFoam/pitzDaily/." "$SMOKE_CASE/"
(
  cd "$SMOKE_CASE"
  blockMesh > log.blockMesh 2>&1
  simpleFoam > log.simpleFoam 2>&1
  grep -q '^End' log.simpleFoam
  tail -n 15 log.simpleFoam
)
```

## 6. 可視化サーバでParaView Serverをコンパイルし、ANFへインストールする

### 6-1. LinuxサーバとWindowsクライアントの役割

ParaViewには、データを読み込んで処理する**サーバー**と、ボタンや表示画面を持つ**クライアント**があります。今回のLinux側の実行ファイルは`pvserver`です。LinuxサーバがANF上の解析結果を読み、手元のWindows版ParaViewの画面で操作と結果確認を行います。ケースをWindowsにコピーしたり、WindowsからANFをマウントしたりする必要はありません。

| 場所 | 役割 |
|---|---|
| Slurmクラスタ | OpenFOAMで計算し、ANFに結果を書き出す |
| CycleCloudのSingle VM（Linux） | 自分のVM上で`pvserver`をビルドし、ANFへインストール。同じVMから`pvserver`を起動 |
| Windows PC | 同じバージョンのParaViewをインストールし、SSHトンネル越しにサーバへ接続 |

今回は両側とも**ParaView 5.11.2**に揃えます。Linux側は**Qt GUIなし、MPIなし、Pythonなし**、GPUやデスクトップを必要としない**OSMesaによるCPU描画**で作ります。Linuxにxrdp、X11転送、GUI用パスワードは不要です。ParaView側のMPIを無効にしてもOpenFOAMのMPI並列計算には影響しません。`.foam`はParaView標準のOpenFOAM Readerで読めます。

### 6-2. CycleCloudのSingle VMを準備する

OpenFOAMのビルド、確認が終わり、第4-1節で確保した対話シェルをまだ開いている場合は、そこで`exit`して計算ノードを解放します。OpenFOAMはANFに残るため、作り直す必要はありません。次の作業は別のVMで行います。

**ここは管理者と一緒に行います。** 既存のSlurmクラスタに入れるのではなく、CycleCloudの画面で別のVMを作ります。

1. CycleCloudで新規作成を開き、テンプレートに**Single VM**を選びます。既に作成済みならそのVMを使います。
2. VMに`paraview-vis`などの名前を付け、OSイメージに`microsoft-dsvm:ubuntu-hpc:2204:latest`を指定します。リージョン、VNet、サブネットは、既存ANFへ到達でき、許可された経路からSSHできるものを選びます。初回の目安は8 vCPU、32 GBメモリですが、必要量は解析結果やビルド並列数により変わります。GPU、InfiniBandは不要です。
3. 起動して準備完了を確認し、一般ユーザーでSSH公開鍵接続します。Bastionを使う場合は第8-1節の経路を使えます。`hostname`でschedulerやHBv3ではなく可視化サーバに入ったことを確認します。**`pvserver`起動前に、第8-1節のTCP 11111を遮断する設定を済ませます。**
4. 第3-2節に沿って既存ANFを**計算ノードと同じ絶対パス**（例：`/anf`や`/stg01`）へマウントします。新規ボリュームは不要です。利用者のUID/GID、export policy、配置先への書き込み権限、計算結果の読み取り権限を確認します。

**可視化サーバ上で管理者が**不足するOSパッケージを追加します。`libosmesa6-dev`は画面なしで描画するための開発用ライブラリです。

```bash
sudo -A apt-get update
sudo -A apt-get install -y build-essential cmake ninja-build git ca-certificates \
  libosmesa6-dev
```

以前のGUIビルドで不足した`xmlpatterns`はQtのヘルプ生成用です。今回の**Qtを無効にした新規ビルド**では、そのエラーを直すために`qtxmlpatterns5-dev-tools`を追加する必要はありません。

### 6-3. 可視化サーバで保存先を設定し、ソースを取得する

**ここからは可視化サーバのSSH端末で、一般ユーザーとして実行します。** OpenFOAM用の環境やMPI moduleを読み込む必要はありません。

```bash
export ANF_MOUNT=/anf
export APP_ROOT="$ANF_MOUNT/apps"
export HPC_WORK="$ANF_MOUNT/work/$USER"
export PV_VERSION=5.11.2
export PV_SOURCE="$HPC_WORK/src/ParaView-v$PV_VERSION"
export PV_BUILD="$HPC_WORK/build/ParaView-v$PV_VERSION-osmesa"
export PARAVIEW_HOME="$APP_ROOT/paraview/$PV_VERSION-osmesa"
export BUILD_JOBS=4
mountpoint -q "$ANF_MOUNT" && \
  mkdir -p "$HPC_WORK/src" "$HPC_WORK/build" "$HPC_WORK/logs" "$PARAVIEW_HOME"
test -w "$HPC_WORK" && test -w "$PARAVIEW_HOME"
df -h "$HPC_WORK" "$PARAVIEW_HOME"
```

これは標準配置の例です。第3-3節で`/anf`などを使った場合は、`ANF_MOUNT`、`APP_ROOT`、`HPC_WORK`を実際の値に変更します。`PARAVIEW_HOME`を個別に決めた場合はその値も反映します。マウントや書き込みの確認に失敗した場合は先に進みません。数十GBの空きを確認してください。`PV_SOURCE`は設計図、`PV_BUILD`はコンパイルの作業場所、`PARAVIEW_HOME`は完成品の場所です。**以前のGUI版のビルドディレクトリとインストール先は使い回さず**、`-osmesa`付きで分けます。

初回だけ、VTKなどの関連ソース（submodule）もまとめて取得します。同じタグのソースを取得済みなら、上書きせず下の確認から進めます。

```bash
git clone --branch "v$PV_VERSION" --depth 1 --recurse-submodules \
  --shallow-submodules \
  https://gitlab.kitware.com/paraview/paraview.git "$PV_SOURCE"
```

```bash
set -o pipefail
git -C "$PV_SOURCE" rev-parse HEAD \
  | tee "$HPC_WORK/logs/paraview-source-commit.txt"
git -C "$PV_SOURCE" describe --tags --exact-match HEAD
git -C "$PV_SOURCE" submodule status --recursive \
  | tee "$HPC_WORK/logs/paraview-submodules.txt"
test -f "$PV_SOURCE/VTK/CMake/vtkModule.cmake"
```

タグが`v5.11.2`であることを確認します。submodule一覧の行頭が`-`（未取得）または`+`（指定コミットと不一致）なら、`git -C "$PV_SOURCE" submodule update --init --recursive`で揃え、再確認します。既存ソースに編集がある場合は上書きせず、新しい場所へ取得します。

### 6-4. CMakeで設定し、コンパイル、インストールする

**各ブロックが成功してから次へ進みます。** 最初のコマンドは「何をどう作るか」の設定です。`-S`はソース、`-B`は作業場所、`CMAKE_INSTALL_PREFIX`がANF上の最終配置先です。`VTK_USE_X=OFF`でXサーバー不要、`VTK_OPENGL_HAS_OSMESA=ON`で画面なしのCPU描画を選びます。

```bash
cmake -S "$PV_SOURCE" -B "$PV_BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$PARAVIEW_HOME" \
  -DPARAVIEW_USE_QT=OFF \
  -DPARAVIEW_USE_MPI=OFF \
  -DPARAVIEW_USE_PYTHON=OFF \
  -DPARAVIEW_BUILD_TESTING=OFF \
  -DVTK_USE_X=OFF \
  -DVTK_OPENGL_HAS_EGL=OFF \
  -DVTK_OPENGL_HAS_OSMESA=ON \
  2>&1 | tee "$HPC_WORK/logs/paraview-osmesa-configure.log"
```

次は実行ファイルを作る工程です。（ここは結構、時間がかかります。）`BUILD_JOBS=4`はCPUコアの数ではなく、同時に進めるコンパイル処理の上限です。`Killed`で止まった場合はメモリ不足の可能性があるため、ログを確認し、必要なら`BUILD_JOBS=2`に下げて同じビルドを再開します。接続が切れた場合も、再接続後に第6-3節の変数を同じ値に設定し、ソースや作業場所を消さずに再開します。

```bash
set -o pipefail
cmake --build "$PV_BUILD" --parallel "$BUILD_JOBS" \
  2>&1 | tee "$HPC_WORK/logs/paraview-osmesa-build.log"
```

成功したら、完成品をANFへコピーします。配置先を変える場合は、環境変数を変えるだけでなく設定工程の`CMAKE_INSTALL_PREFIX`も指定し直します。既存の共有インストールには上書きしないでください。

```bash
cmake --install "$PV_BUILD" \
  2>&1 | tee "$HPC_WORK/logs/paraview-osmesa-install.log"
```

最後に、**ANF上の`pvserver`が実行できること**を確認します。

```bash
test -x "$PARAVIEW_HOME/bin/pvserver"
"$PARAVIEW_HOME/bin/pvserver" --version
ldd "$PARAVIEW_HOME/bin/pvserver" \
  | tee "$HPC_WORK/logs/paraview-osmesa-ldd.log"
```

`5.11.2`と表示され、`ldd`に`not found`がなければ次へ進みます。LinuxのGUIアプリ`paraview`がないのは正常です。ここではバージョン確認のみで、接続の待ち受けは第8章で開始します。可視化サーバはSlurmの割り当てではないため、SSHから`exit`してもVMは停止しません。

## 7. ANF 上から MotorBike を実行する

### 7-1. 作業リポジトリを共有領域へ置く

ヘッドノード に戻り、作業用コピーを ANF に置く。ホームが共有されていると決めつけず、`srun` 先からも同じパスで読めることを確認する。原稿や既存結果はコピーしない。

**同じターミナルなら、第3-3節の変数はヘッドノード側にも残っています。** 新しく接続した場合は、第3-3節を自分の保存先で再実行してから以下へ進んでください。コピー元のリポジトリを別の場所に置いた場合は、`rsync`の`$HOME/case01-openfoam-motorbike/`を実際の場所に変えます。

```bash
mountpoint -q "$ANF_MOUNT"
mkdir -p "$HPC_WORK/case01-openfoam-motorbike"
rsync -a --exclude='.git' --exclude='zenn/' \
  --exclude='runs/' --exclude='results/' --exclude='.env' \
  "$HOME/case01-openfoam-motorbike/" \
  "$HPC_WORK/case01-openfoam-motorbike/"

cd "$HPC_WORK/case01-openfoam-motorbike"
export FOAM_BASHRC="$OPENFOAM_ROOT/OpenFOAM-v2312/etc/bashrc"
source "$FOAM_BASHRC" WM_COMPILER=Gcc WM_MPLIB=OPENMPI \
  WM_PRECISION_OPTION=DP WM_LABEL_SIZE=32 WM_COMPILE_OPTION=Opt
foamVersion
mpirun --version
sinfo -o "%P %a %D %c %m"
```

既存の別インストールを使う場合は `FOAM_BASHRC` をその絶対パスへ置き換える。付属ジョブはこの変数を読むため、ジョブファイル自体のパス変更は不要。

### 7-2. 2種類の実行方法と、共通の準備

**一般ユーザーがヘッドノードで実行します。** 第7-1節でコピーした作業ディレクトリに移動し、`FOAM_BASHRC`を設定しておきます。

| 方法 | VMと台数 | partition | 1台あたり | 合計 | ジョブスクリプト |
|---|---|---|---:|---:|---|
| ① InfiniBand | HBv3×2 | `hpc` | 64プロセス | 128プロセス | [run_motorbike_ib.sh](./run_motorbike_ib.sh) |
| ② Ethernet | F8asv7×2 | `htc` | 8プロセス | 16プロセス | [run_motorbike_ether.sh](./run_motorbike_ether.sh) |
| ② 上記共に必要なスクリプト | - | - | - | - | [motorbike-common.sh](./motorbike-common.sh) |

「プロセス」は仕事を分担する計算プログラムの数です。①は64個ずつ2台で動かします。HBv3の全コアを使う指定ではありません。どちらも1プロセスに1 CPUを割り当て、ノードを専有します。

**partitionの名前だけではVMの種類は決まりません。** 管理者が`hpc`をHBv3、`htc`をF8asv7に対応させていること、各2台を起動できること、SMTを除いた必要CPU数をSlurmが割り当てられることを確認します。混在partitionなら、管理者指定の制約を加える必要があります。スクリプトはVMを作成、変更しません。

今回の2種類は**第5-2節で作った、Slurm連携とUCXに対応するThirdPartyのOpenMPI 4.1.2**を使います。別のMPI moduleを追加で読み込みません。ジョブ内と各ノードの事前確認でも`WM_MPLIB=OPENMPI`を明示し、`mpirun`には同じ`MPI_ARCH_PATH`を渡します。UCXなどの実行時依存は、両partitionのノードに必要です。

```bash
cd "$HPC_WORK/case01-openfoam-motorbike"
mkdir -p results
sinfo -N -p hpc,htc -o "%N %P %t %c %m"
mpirun --version
ompi_info --param ras slurm
ls run_motorbike_ib.sh run_motorbike_ether.sh motorbike-common.sh
```

`sbatch`は計算の予約です。実行ファイルを直接起動する`bash run_motorbike_ib.sh`ではなく、必ず下の`sbatch`で投入します。実行権限を付ける`chmod +x`は必須ではありません。

### 7-3. ① HBv3×2台：InfiniBandで128プロセス

InfiniBandは、計算ノード同士がデータを高速に交換するネットワークです。ここではOpenMPIの`ucx`という通信機能を使い、UCXの通信方法を`rc,sm,self`に限定します。**ノード間の計算データをTCPへ自動で切り替えない**設定です。ジョブの起動、管理の通信まで、すべてInfiniBandになるという意味ではありません。

**新しいscheduler端末で投入するときは、`UCX_NET_DEVICES`の設定や`sbatch`の前に、同じ端末で次の3行を実行します。** パスは今回のHBv3で確認した例です。計算ノードのイメージが異なる場合は、第4-2節に沿って実際のHPC-Xの配置先を確認してください。

```bash
export UCX_PREFIX="/opt/hpcx-v2.25.1-gcc-doca_ofed-ubuntu22.04-cuda13-x86_64/ucx"
export UCX_LIBDIR="$UCX_PREFIX/lib"
export PATH="$UCX_PREFIX/bin:$PATH"
```

`PATH`への追加を忘れると、IBポートが正常でもジョブの事前確認が`ucx_info: command not found`で停止します。設定後、同じ端末から`hpc`の計算ノードで実際のInfiniBandデバイス名を調べます。schedulerのデバイス名で代用しないでください。

```bash
srun --partition=hpc --nodes=1 --ntasks=1 --time=00:10:00 \
  bash --noprofile --norc -c 'hostname; ibv_devinfo; ucx_info -d'
```

`ibv_devinfo`の`hca_id`と`port`を見ます。`state: PORT_ACTIVE`、`link_layer: InfiniBand`であるポートを選びます。`ibv_devinfo`、`ucx_info`がなければ、管理者にRDMAドライバー、診断ツール、UCXを確認してもらいます。Ubuntuでは診断ツールは`ibverbs-utils`、`ucx-utils`などですが、既存のHPC用ドライバーやMPIを勝手に置換しないでください。

次は**例**です。`mlx5_ib0:1`を、確認できた実際の名前へ置き換えます。両ノードで同じ名前が使える構成が前提です。

```bash
export UCX_NET_DEVICES="mlx5_ib0:1"
sbatch --export=ALL run_motorbike_ib.sh
```

sbatch でジョブ投入をした後、HBv3 x 2台の計算ノードが起動することを確認して下さい。
<p align="center">
<img src="images/img_cc_hbv3_ready.jpg">
<em>図: 計算ノードHBv3 x 2台が起動した状態</em>
</p>

またジョブの実行状態は squeue コマンドで確認することができます。
<p align="center">
<img src="images/img_squeue1.jpg">
<em>図: squeue コマンドでジョブ実行状態を確認</em>
</p>

### 7-4. ② F8asv7×2台：Ethernetで16プロセス

こちらはInfiniBandを使わず、VMのプライベートEthernetをTCPで使います。計算ノードのネットワーク名を確認します。

```bash
srun --partition=htc --nodes=1 --ntasks=1 --time=00:10:00 \
  bash --noprofile --norc -c 'hostname; ip -br -4 addr; ip -4 route'
```

プライベートIPが付いた、計算ノード間の経路に使うインターフェースを選びます。次の`eth0`は例で、実際には`ens...`などの場合があります。`lo`やコンテナ用のネットワークは選びません。両ノードで同じ名前を使える必要があります。確認後、以下のようにジョブを投入します。投入後は、HBv3 での実行時と同様、squeue コマンドでジョブの状態を確認します。

```bash
export ETH_IFACE="eth0"
sbatch --export=ALL run_motorbike_ether.sh
```

OpenMPIの`ob1`と`self,vader,tcp`を明示し、同じノード内は共有メモリ、**ノード間は指定EthernetのTCP**を使います。前に設定したUCX変数が残っていても、こちらはUCX PMLを使いません。管理用TCPも同じインターフェースへ指定します。ノード間の必要な通信をファイアウォール、NSGが許可していることを管理者と確認してください。インターネットへMPIのポートを公開する必要はありません。

Ethernetジョブの投入に`UCX_NET_DEVICES`の設定や`ucx_info`コマンドは不要です。ただし、共用するOpenMPIの実行時依存ライブラリは必要です。メッシュ生成、初期場の配置、解析、再構築にはInfiniBand版と同じ処理を使うため、既存の投入先を更新する場合は、Ethernetの投入スクリプトだけでなく最新の[motorbike-common.sh](./motorbike-common.sh)も確認してください。

### 7-5. ジョブスクリプトの読み方と処理の流れ

両スクリプトは先頭の`#SBATCH`でpartition、台数、プロセス数、制限時間を指定します。処理本体は共通の[motorbike-common.sh](./motorbike-common.sh)です。**3ファイルとも共有領域に置き、そのディレクトリから投入**してください。Slurmは投入スクリプトを保存しますが、共通ファイルも自動でコピーしてくれるわけではありません。実行中はファイルを変更しません。

| 指定 | 意味 |
|---|---|
| `--nodes=2` | 必ず2台を使う |
| `--ntasks=128` / `16` | 全体のMPIプロセス数 |
| `--ntasks-per-node=64` / `8` | 各ノードのプロセス数 |
| `--cpus-per-task=1` | 各プロセスに1コア割り当て |
| `--exclusive` | ノードを専有する。使わないコアがあってもVMの費用に注意 |
| `--time=02:00:00` | 計算全体の制限時間。足りなければ投入前に管理者の上限内で変更 |
| `--output=results/slurm-%j.out` | `%j`をjob IDに置換してログを保存 |

MPI側も`ppr:64:node`または`ppr:8:node`で配置を固定します。公式Allrunの6分割設定は使わず、メッシュを合計プロセス数へ分割します。元の[motorbike.sbatch](./motorbike.sbatch)は以前の1台、8プロセス例として残しますが、この2方式では使いません。

| 工程 | コマンド | 何をしているか |
|---|---|---|
| ケース準備 | 公式ケースと形状をコピー | 元チュートリアルを変更せず `runs/<job-id>/` へ配置。v2312 の公式ケースに `system/decomposeParDict` がない場合は `system/decomposeParDict.6` を元に作成 |
| 通信確認 | `srun`で各ノード確認、`mpirun ... hostname` | デバイス、共有パスを確認し、MPIを2台に配置できるか確認 |
| 特徴線 | `surfaceFeatureExtract` | 形状の角、特徴線を抽出 |
| 背景メッシュ | `blockMesh` | 直方体の粗いメッシュを生成 |
| 形状適合 | `snappyHexMesh -overwrite` | 形状周囲を細分化し、表面に合わせる。両方式とも生成時の境界面の歪み上限を `maxBoundarySkewness=4` に設定 |
| セル集合 | `topoSet` | 辞書に従ってセル集合などを生成 |
| 初期場、診断 | `cp -a 0.orig/. 0/`、`checkMesh` | メッシュ生成で `0/` がすでにある場合も、初期場と境界条件を直下に配置し、メッシュ品質を確認 |
| 分割 | `decomposePar` | ①128、②16プロセスへ計算領域を分配 |
| 初期化 | `potentialFoam -parallel -writephi` | 流れ場の初期化を補助 |
| 本解析 | `simpleFoam -parallel` | 速度、圧力、乱流量を反復計算 |
| 結果集約 | `reconstructPar -latestTime` | 最新の並列結果を一つのケースへ再構築 |

メッシュ生成は逐次実行するため、大きなメッシュの作成には不向きです。また、`solver-seconds.txt` は本解析だけの経過時間で、コンパイル、メッシュ生成、再構築時間は含まれません。

### 7-6. ジョブ終了後の確認

実行開始後はケースの中に診断ログが生成されます。

```bash
export CASE="$HPC_WORK/case01-openfoam-motorbike/runs/$JOB_ID"
cat "$CASE/mpi-environment.txt"
cat "$CASE/log.network-preflight"
sort "$CASE/log.mpi-hosts" | uniq -c
tail -n 30 "$CASE/log.simpleFoam"
```

`log.mpi-hosts`は①なら各ホスト64行、②なら8行が目安です。MPIのbinding/map表示も同じログに入るので、ホスト名の行を確認します。`mpi-environment.txt`で①は`pml ucx`、`UCX_TLS`等の引数、②は`pml ob1`、`btl ... tcp`と指定インターフェースを確認できます。①のUCX診断は`log.potentialFoam`／`log.simpleFoam`にも記録します。（`hostname`の成功だけでは通信性能の証明にはなりません。）

終了後、次を確認します。

```bash
test -f "$CASE/motorBike.foam"
tail -n 20 "$CASE/log.checkMesh"
tail -n 30 "$CASE/log.simpleFoam"
cat "$CASE/solver-seconds.txt"
foamListTimes -case "$CASE" -latestTime
grep -E '^(flowVelocity|pressure|turbulentKE|turbulentOmega)' \
  "$CASE/0.orig/include/initialConditions"
foamDictionary "$CASE/constant/transportProperties" -entry nu -value
foamDictionary "$CASE/constant/turbulenceProperties" -entry RAS -value
foamDictionary "$CASE/system/controlDict" -entry endTime -value
```

`COMPLETED` と `0:0`、`Mesh OK`、log.simplefoam の `Finalizing parallel run` が記載されていることを確認する。ただし、**500反復を終了しただけで物理的に正しい解、十分な収束とは言えないの点はご留意ください。**。残差の推移、連続性誤差、抗力係数の安定性、境界条件、メッシュ品質を確認する。標準辞書に残差による自動停止条件はないため、終了反復と収束判定は別である。

## 8. ParaView で結果を可視化する

### 8-1. SSHトンネルとWindowsクライアントを準備する

```text
Windows版ParaView → Windowsの127.0.0.1:11111
                      ↓ SSHトンネル（公開鍵認証）
                  Linux可視化サーバのTCP 11111 → pvserver → ANF上のケース
```

SSHトンネルは、Windowsの自分専用の入口に来た通信を、暗号化したSSH経由でLinuxへ運ぶ仕組みです。ParaViewクライアントにLinuxのパスワードを入れるのではなく、**SSH接続の段階で従来どおり公開鍵認証**を使います。

**可視化サーバのTCP 11111は、インターネットにもVNet内にも直接開放しません。** ParaView 5.11.2の`pvserver`はループバックだけで待ち受ける構成ではなく、ParaViewの接続自体もSSHのような認証、暗号化は行いません。起動前に管理者が可視化VM宛てTCP 11111の受信拒否を設定します。AzureでNSGを使う場合は、既定のVNet内通信許可や既存の広い許可ルールより優先される拒否ルールを、**可視化VMだけを対象に**入れます。SSH（TCP 22）は既存の許可経路に限って維持します。共有VMでは他のローカルユーザーからも接続できるため、本手順は信頼できる利用者だけが入れる専用VMを前提とします。


### 8-2. 可視化サーバで`pvserver`を起動する

可視化VMへSSH公開鍵でログインし、一般ユーザーで実行します。別端末で再開した場合は第6-3節の`ANF_MOUNT`、`PARAVIEW_HOME`をビルド時と同じ値に設定します。`CASE`は第7章で成功したジョブの**実際の絶対パス**に置き換えます。計算と可視化のユーザーが異なる場合は、計算したユーザー側の作業ディレクトリを指定します。

```bash
export CASE="/anf/work/azureuser/case01-openfoam-motorbike/runs/12345"
mountpoint -q "$ANF_MOUNT" &&
  test -x "$PARAVIEW_HOME/bin/pvserver" &&
  test -r "$CASE/motorBike.foam" &&
  printf 'Windowsのファイル画面で開くパス: %s/motorBike.foam\n' "$CASE"
```

パスが表示されなければ起動前に設定、マウント、権限を確認します。表示されたパスは接続後に使います。

**別のVMでビルドしたParaViewをANFから起動する場合も、OSMesaの実行時ライブラリは起動先の可視化VMに必要です。** `libOSMesa.so.8: cannot open shared object file` が出る場合は、schedulerや計算ノードではなく、**可視化VM（Ubuntu 22.04）**上で管理者が次を実行します。

```bash
sudo -A apt-get update && sudo -A apt-get install -y libosmesa6
```

起動だけなら第6章のビルド用パッケージ`libosmesa6-dev`は不要です。`libOSMesa.so.8`の不足だけなら、ParaViewの再ビルドやOpenFOAMの再計算も不要です。

```bash
ldd "$PARAVIEW_HOME/bin/pvserver" | grep -E 'libOSMesa|not found'
```

`libOSMesa.so.8`の後にライブラリのパスが表示され、`not found`がないことを確認してから起動します。

```bash
env -u DISPLAY "$PARAVIEW_HOME/bin/pvserver" \
  --force-offscreen-rendering --server-port=11111
```

`Accepting connection(s)`が出れば待ち受け中です。コマンドが終わらずプロンプトが戻らないのは正常です。この端末を開いたままにします。必要なら別のLinux端末で`ss -lnt 'sport = :11111'`を実行し、待ち受けを確認できます。ここではまだ描画の成功までは確認できていません。

### 8-3. Windowsからトンネルを開き、ParaViewを接続する

**WindowsのPowerShell**で `ssh -V` を実行し、OpenSSHクライアントが使えることを確認します。VPNなどを通じて可視化VMへ直接SSHできる場合は、次のIP、ユーザー名、秘密鍵のパスを自分の値に置き換えて実行します。

```powershell
ssh -N -o ExitOnForwardFailure=yes -i "$HOME\.ssh\id_ed25519" -L 127.0.0.1:11111:127.0.0.1:11111 azureuser@10.0.0.20
```

**Azure Bastion経由の場合**は、Bastion Standard以上でネイティブクライアント対応を有効にし、WindowsのAzure CLIで対象サブスクリプションへログインします。次の値を置き換え、接続先にはschedulerではなく**可視化VMのAzureリソースID**を指定します。PowerShellの1つ目のウィンドウで実行します。

```powershell
az network bastion tunnel --name "BASTION_NAME" --resource-group "BASTION_RG" --target-resource-id "VIS_VM_RESOURCE_ID" --resource-port 22 --port 50022
```

そのまま開いておき、2つ目のPowerShellで実行します。

```powershell
ssh -N -o ExitOnForwardFailure=yes -i "$HOME\.ssh\id_ed25519" -p 50022 -L 127.0.0.1:11111:127.0.0.1:11111 azureuser@127.0.0.1
```

Bastionの`50022`はSSH接続用で、ParaViewへ入力するポートではありません。`ssh -N`はログインシェルを開かず転送だけを行うので、接続後に画面が静かなのは正常です。初回のホスト鍵は管理者から得たフィンガープリントと照合してください。SSH転送が禁止されている場合は管理者へ相談し、TCP 11111を直接開放して回避しないでください。

**Windows版ParaViewの画面**で次を行います。

Windows クライアントに ParaView をインストールします。 Windowsでは[公式の5.11系配布ページ](https://www.paraview.org/files/v5.11/)から **`ParaView-5.11.2-Windows-Python3.9-msvc2017-AMD64.msi`** を取得します。`MPI`付きではない方です。Linuxサーバと同じ**5.11.2**を選び、インストーラーの案内に沿って導入します。ファイル名の`Python3.9`は配布物の表記で、この演習のために別途Pythonを入れる必要はありません。

1. `File` → `Connect` → `Add Server`を選びます。
2. `Name`に`MotorBike-SSH`など、`Server Type`に`Client / Server`、`Host`に**`127.0.0.1`**、`Port`に**`11111`**を入れます。`Host`はLinuxのIPではありません。

<p align="center">
<img src="images/img_paraview_setup2.jpg">
<em>図: ParaView クライアントで ParaView サーバを指定 (1)</em>
</p>

3. `Configure`で`Startup Type`を`Manual`にして保存し、作成した接続を選んで`Connect`します。`Manual`は、Linuxの`pvserver`を自分で起動済みという意味です。

<p align="center">
<img src="images/img_paraview_setup2.jpg">
<em>図: ParaView クライアントで ParaView サーバを指定 (2)</em>

4. 接続後、`File` → `Open`で第8-2節に表示された**Linux側の`motorBike.foam`**を選び、ファイル選択画面の右下の **`OK`** を押します。ここで見えるのはWindowsの`C:\`ではなく、サーバーから見たファイルです。ジョブ41なら `runs/41/motorBike.foam` を選びます。`500` や `processor...` フォルダーを直接開く必要はありません。

<p align="center">
<img src="images/img_paraview_setup5.jpg">
<em>図: ParaView クライアントで可視化したい結果ファイルを選択</em>
</p>

5. ファイル選択画面が閉じたら、左上の **`Pipeline Browser`** で `motorBike.foam` を選び、左側の **`Properties`** パネル上部にある **`Apply`** を押します。`Apply` はファイル選択画面のボタンではありません。設定を適用済みで未反映の変更がなければ、灰色になるのは正常です。

<p align="center">
<img src="images/img_paraview_output1.jpg">
<em>図: ParaView クライアントで結果を表示 (1)</em>
</p>

6. 右側の **`RenderView`** にモデルが表示されれば、データの読み込みと描画は成功です。**最初に四角い箱が見えても正常です。** `Surface` 表示では空気の計算領域の外面がバイクを隠します。上部の時刻欄で最新の保存反復を選び（ジョブ41では `500`）、次節でバイクと流線を表示します。定常計算の `Time = 500` は反復ラベルで、500秒後という意味ではありません。

| 症状 | 最初に確認すること |
|---|---|
| 接続できない | `pvserver`が待ち受け中か、SSH端末が開いたままか、Windows側でホスト`127.0.0.1`、ポート`11111`を選んだか |
| ポートが既に使われている | Windows側だけ競合しているなら、`-L 127.0.0.1:21111:127.0.0.1:11111`とクライアントの`Port=21111`に揃える。Linuxのポートは変更しない |
| バージョン不一致 | Windowsの`Help` → `About`とLinuxの`pvserver --version`を比較し、両方5.11.2に揃える |
| 接続後にケースが見えない | 可視化VMでANFのマウント、ケースの絶対パス、ファイルと親ディレクトリの権限を確認 |
| 接続後に描画で失敗する | Linux端末のエラーを確認し、`ldd`の`not found`と第6-4節のOSMesa、X無効設定を確認。`DISPLAY`の手動設定やxrdp導入は不要 |

### 8-4. フィルターで結果を見る

#### バイクだけを表示する

1. 左上の `Pipeline Browser` で `motorBike.foam` を選びます。左側の `Properties` を下にスクロールして **`Mesh Regions`** を探します。
2. **`group/motorBikeGroup` だけ**にチェックを入れ、`internalMesh`、`group/wall`、その他の境界は外します。`group/motorBikeGroup` はバイクの壁面をまとめた項目なので、`patch/motorBike_chain...` などを個別に選ぶ必要はありません。
3. **`Apply`** を押します。バイクが小さければ `Reset Camera` で表示を合わせます。上部の着色メニューで `Solid Color` を選ぶと形が見やすくなります。表面の圧力を見る場合は `Cell Arrays` の `p` を有効にして `Apply` を押し、着色を `p` にします。正、負は出口の基準に対する差を示します。

#### バイクの周りに流線を重ねる

1. バイクを表示したまま `File` → `Open` で**同じ `motorBike.foam` をもう一度開きます**。`Pipeline Browser` に同名の項目が2つ並びます。1つ目はバイク用、2つ目は空気領域用です。
2. **2つ目**を選び、`Mesh Regions` は **`internalMesh` だけ**にチェックを入れます。`Cell Arrays` の **`U`** と **`Create cell-to-point filtered data`** をオンにし、`Apply` を押します。流線には空気領域の点上の速度ベクトルが必要で、バイクの壁面だけからは作れません。
3. 2つ目を選んだまま **`Ctrl + Space`** で `Stream Tracer` を検索して追加します。バイクの上流から高さを変えて流線を出す例として、次の値を入力して **`Apply`** を押します。

   | 項目 | 設定例 |
   |---|---|
   | `Vectors` | `U` |
   | `Seed Type` | `Line` |
   | `Point1` | `(-2, 0, 0.25)` |
   | `Point2` | `(-2, 0, 2.2)` |
   | `Resolution` | `20` |
   | `Integration Direction` | `Forward` |

4. 箱が残っていたら、**2つ目の `motorBike.foam` の目のアイコンだけをオフ**にします。1つ目の `motorBike.foam` と `StreamTracer1` は表示したままにします。バイクは `Solid Color`、流線は `U` の `Magnitude`（速度の大きさ、m/s）にすると見分けやすくなります。

流線は選択した保存反復の定常平均流れを示すもので、乱流渦の動画ではありません。中央断面も見たい場合は、`StreamTracer1` ではなく **2つ目の `motorBike.foam`** を選び直して `Slice` を追加します。例えば `Origin=(0,0,1)`、`Normal=(0,1,0)` で y=0 の断面を表示し、`U` の `Magnitude` で着色できます。

`File` → `Save Screenshot` で画像を保存できます。比較用の画像には、カラーバーの上下限、単位、保存反復、断面を使った場合はその位置も記録します。

`.foam` は空ファイルでもよいが、**ケースへの入口にすぎない**。`constant/polyMesh`、再構築した保存反復の `U` / `p`、`system` などの実データがANF上に必要。別の解析と比較する場合は同じ表示範囲に固定する。

確認後はWindows版ParaViewを切断し、Linux側で`pvserver`が残っていれば起動端末で`Ctrl+C`を押します。続いてWindowsのSSHトンネルと、使った場合はBastionのトンネルも`Ctrl+C`で終了します。不要になった可視化VMの停止はCycleCloudで行います。Slurmクラスタは停止しません。

<p align="center">
<img src="images/img_paraview_output2.jpg">
<em>図: ParaView クライアントで結果を表示 (2)</em>
</p>

以上で完了になります。今回は Azure HPC で OpenFOAM の利用手順を記載しましたが、他CAE や 量子計算化学などの解析アプリも同じような流れで解析や可視化環境を準備します。もし興味がありましたら、是非、他の解析アプリもANFへインストールして実行してみて下さい。ここまで読み進めて頂き、有難うございます。

## 参考情報

- OpenFOAM v2312 ソース配布：https://dl.openfoam.com/source/v2312/
- OpenFOAM v2312 ビルドガイド：https://gitlab.com/openfoam/core/openfoam/-/blob/OpenFOAM-v2312/doc/Build.md
- MPI選択の実装：https://gitlab.com/openfoam/core/openfoam/-/blob/OpenFOAM-v2312/etc/config.sh/mpi
- ThirdPartyの`makeOPENMPI`：上記v2312配布の`ThirdParty-v2312.tgz`に同梱。追加configureオプションは`--`の後に指定
- OpenMPI 4.1.2のSlurm検出：https://github.com/open-mpi/ompi/blob/v4.1.2/config/orte_check_slurm.m4
- Slurmの電源管理コマンド：https://slurm.schedmd.com/scontrol.html
- CycleCloudとSlurmの連携：https://learn.microsoft.com/azure/cyclecloud/slurm
- https://gitlab.com/openfoam/core/openfoam/-/tree/OpenFOAM-v2312/tutorials/incompressible/simpleFoam/motorBike
- ANF Linux mount options：https://learn.microsoft.com/azure/azure-netapp-files/performance-linux-mount-options
- ParaView 5.11.2 ビルドガイド：https://gitlab.kitware.com/paraview/paraview/-/blob/v5.11.2/Documentation/dev/build.md
- Azure Bastionのネイティブクライアント接続：https://learn.microsoft.com/azure/bastion/connect-vm-native-client-windows
- ParaView 5.11公式ユーザーガイド：https://docs.paraview.org/en/v5.11.2/
- https://www.openfoam.com/documentation/
- https://docs.paraview.org/en/latest/
