# deb-build

ROS 2 パッケージから `.deb` パッケージを自動生成するための Docker イメージおよび GitHub Actions（Composite Action）です。  
Humble / Jazzy / Kilted / Lyrical / Rolling など、公式 Docker イメージ（`ros:<distro>` / `osrf/ros:<distro>-*`）が提供されている任意の ROS 2 ディストリビューションに対応します。

## GitHub Actions での利用例

### 基本（単一ディストリビューション）

```yaml
name: Release .deb

on: push

jobs:
  release:
    runs-on: ubuntu-latest
    permissions:
      contents: write

    steps:
      - uses: actions/checkout@v4

      - id: build
        uses: eieioF11/deb-build@github-actions
        with:
          distro: jazzy # 省略時は humble

      - uses: softprops/action-gh-release@v2
        if: startsWith(github.ref, 'refs/tags/')
        with:
          files: ${{ steps.build.outputs.archives }}/*.deb
```

### 複数 ROS 2 ディストリビューション / アーキテクチャ（Matrix ビルド）

生成される `.deb` ファイル名にはディストリビューション名・OS コードネーム・アーキテクチャが含まれるため（例: `ros-jazzy-my-pkg_0.1.0-0noble_amd64.deb`, `ros-jazzy-my-pkg_0.1.0-0noble_arm64.deb`）、同一の GitHub Release にそのまま複数ディストリビューション・複数アーキテクチャ分をアップロードできます。

```yaml
name: Release .deb

on: push

jobs:
  release:
    runs-on: ${{ matrix.target.runner }}
    permissions:
      contents: write
    strategy:
      fail-fast: false
      matrix:
        distro: [humble, jazzy, kilted, rolling]
        target:
          - arch: amd64
            runner: ubuntu-latest
          - arch: arm64
            runner: ubuntu-24.04-arm

    steps:
      - uses: actions/checkout@v4

      - id: build
        uses: eieioF11/deb-build@github-actions
        with:
          distro: ${{ matrix.distro }}

      - uses: softprops/action-gh-release@v2
        if: startsWith(github.ref, 'refs/tags/')
        with:
          files: ${{ steps.build.outputs.archives }}/*.deb
```

### カスタム PPA / rosdep を使う場合（例: Humble 向け PPA）

特定の PPA（例: `https://eieiof11.github.io/ppa`）に依存するパッケージをビルドする場合は、`apt_repos` と `rosdep_urls` を指定します。

```yaml
      - id: build
        uses: eieioF11/deb-build@github-actions
        with:
          distro: humble
          apt_repos: |
            deb [arch=$ARCH] https://eieiof11.github.io/ppa $OS_VERSION main | https://eieiof11.github.io/ppa/ppa.key
          rosdep_urls: |
            https://eieiof11.github.io/ppa/rosdep.yaml
```

### ARM64 向けにビルドする場合

#### ネイティブ ARM64 ランナーを使う場合（推奨・高速）

`ubuntu-24.04-arm` を指定するだけでネイティブに ARM64 ビルドが実行されます（`platform` 指定不要）。

```yaml
jobs:
  release-arm64:
    runs-on: ubuntu-24.04-arm
    steps:
      - uses: actions/checkout@v4

      - id: build
        uses: eieioF11/deb-build@github-actions
        with:
          distro: jazzy
```

#### x86_64 ランナー上で QEMU エミュレーションを使う場合

ホストと異なるアーキテクチャを `platform` に指定すると、アクション内で自動的に `docker/setup-qemu-action` が実行されます。

```yaml
      - id: build
        uses: eieioF11/deb-build@github-actions
        with:
          distro: jazzy
          platform: linux/arm64
```

## Inputs

| Input | Default | 説明 |
| --- | --- | --- |
| `distro` | `humble` | 対象の ROS 2 ディストリビューション（`humble`, `jazzy`, `kilted`, `lyrical`, `rolling` 等） |
| `base_image` | `""` (`ros:<distro>`) | ベース Docker イメージを上書き（例: `osrf/ros:jazzy-desktop`） |
| `platform` | `""` (ホスト依存) | Docker ターゲットプラットフォーム（例: `linux/amd64`, `linux/arm64`）。ホストと異なる場合は QEMU を自動セットアップ |
| `source_dir` | `.` | リポジトリ内でパッケージを探索する相対パス |
| `packages_select` | `""` | ビルド対象パッケージ名（スペース区切り） |
| `packages_ignore` | `""` | 無視するパッケージ名（スペース区切り） |
| `apt_repos` | `""` | 追加 APT リポジトリ（1 行 1 件）。`deb ... \| <key_url>` 形式および `$ARCH`, `$OS_VERSION`, `$OS_NAME`, `$ROS_DISTRO` 展開に対応 |
| `rosdep_urls` | `""` | 追加 rosdep YAML の URL（1 行 1 件）。プレースホルダ展開に対応 |
| `extra_apt_packages` | `""` | ビルド前に追加インストールする APT パッケージ（スペース区切り） |
| `rosdep_skip_keys` | `""` | `rosdep install` でスキップするキー（スペース区切り） |
| `before_build` | `""` | ビルド前にコンテナ内で実行するシェルコマンド（`debconf-set-selections` 等） |
| `parallel` | `""` (`nproc`) | 並列ビルド数（`DEB_BUILD_OPTIONS=parallel=N`） |
| `skip_tests` | `false` | `true` の場合、`DEB_BUILD_OPTIONS` に `nocheck` を追加してビルド時テストをスキップ |

## Outputs

| Output | 説明 |
| --- | --- |
| `archives` | 生成された `.deb` ファイルが格納されているディレクトリパス |

## ローカルでの Docker 実行

```bash
# イメージのビルド（例: Jazzy）
docker build --build-arg ROS_DISTRO=jazzy -t ros2-deb-build:jazzy .

# ARM64 向けにビルドする場合
docker build --platform linux/arm64 --build-arg ROS_DISTRO=jazzy -t ros2-deb-build:jazzy-arm64 .

# ROS 2 パッケージのあるディレクトリで .deb をビルド
mkdir -p ./archives
docker run --rm \
  -v "$(pwd):/workspace:ro" \
  -v "$(pwd)/archives:/archives" \
  ros2-deb-build:jazzy
```
