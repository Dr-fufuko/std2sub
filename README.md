<p align="center"><img src="docs/icon.png" width="112" alt="std2sub icon"></p>

<h1 align="center">std2sub</h1>

<p align="center"><b>MNI coordinates → subject native space</b><br>
A small offline macOS app that converts MNI-space coordinates, or whole atlas regions, into an individual subject's T1 space using FSL FLIRT + FNIRT.</p>

<p align="center"><a href="#中文说明">中文说明</a></p>

---

![std2sub, English interface](docs/screenshot_en.jpg)

## What it does

Targeting studies (TMS, TUS, neuronavigation, ROI analyses…) often start from a coordinate reported in MNI space and need the same location in a participant's own T1 image. std2sub does that in one window:

- **Points**: type one or many MNI coordinates (`name R A S`). You get the subject-space **RAS (mm)** and **voxel (i, j, k)** coordinates, from both a **non-linear (FNIRT)** and a **linear (FLIRT)** transform.
- **Whole regions**: pick any region from **AAL**, **Harvard-Oxford** (cortical / subcortical) or **Schaefer 400 (7 networks)**. The whole region is transformed to the T1 and saved as a **mask on the T1 grid** (`.nii.gz`), along with its volume and centroid.
- **Check your input before running**: orthogonal MNI slices show each point (crosshair + sphere) or region (amber outline), with its labels in all four atlases.
- **See the result**: an MNI + T1 side-by-side view shows where each point or region lands in the subject. With linked cursors, clicking either side jumps to the matching location on the other.
- **Registration is done once**: the FLIRT matrix and FNIRT warp are saved next to the T1 and reused automatically. Existing registrations in the folder are detected (via the FNIRT log or the warp's header), or you can point to your own `.mat` + warp. Inverted (`invwarp`) or mismatched files are caught.
- **Chinese / English** interface, light and dark mode.
- **Self-contained**: the built app bundles `flirt`, `fnirt`, `std2imgcoord`, `img2stdcoord`, the MNI152 templates and the atlases, so users need no FSL or Python install.

Results match running FSL by hand: the point coordinates are bit-identical to the original command-line workflow. Region masks agree with `applywarp --interp=nn` + `invwarp` at Dice 0.994–0.997.

## Requirements

- macOS 12 or later, Apple silicon (M1/M2/M3/M4…)
- **To build:** Xcode Command Line Tools and a local [FSL](https://fsl.fmrib.ox.ac.uk/fsl/docs/) 6.0 install (only needed at build time)

## Build

```bash
git clone https://github.com/Dr-fufuko/std2sub.git
cd std2sub/std2sub_app
./build.sh                  # → dist/std2sub.app and dist/std2sub-<version>-macOS-arm64.dmg
```

`build.sh` copies the FSL executables and every dynamic library they need from `$FSLDIR` (default `~/fsl`), fixes the library paths, compiles the SwiftUI app, generates the Harvard-Oxford atlas from your FSL install, and ad-hoc signs the result.

The app is not notarised. On first launch, right-click it → **Open**, or run:

```bash
xattr -dr com.apple.quarantine /Applications/std2sub.app
```

No prebuilt DMG is published here because it would bundle FSL binaries; see [Licences](#licences).

## Usage

1. **Subject T1**: drop a `.nii` / `.nii.gz` file onto the window. All outputs go next to it.
2. **Template**: `MNI152_T1_1mm_brain` (default) for a skull-stripped T1, `MNI152_T1_1mm` for a T1 with skull, or a custom template.
3. **Registration**: *Automatic* reuses a saved or detected registration, or computes FLIRT + FNIRT (usually 10–25 min, once per subject). *Use existing files* takes your own `flirt -omat` matrix and `fnirt --cout` warp.
4. **Coordinates / regions**: one point per line (`AntHipp -24 -12 -30`), and/or **Add atlas region…**.
5. **Convert**. The non-linear (FNIRT) result is highlighted and is usually the one to use; the linear (FLIRT) result is shown for reference.

Outputs (in the T1's folder):

| File | Content |
|---|---|
| `<T1>_to_<template>.mat` / `_warp.nii.gz` | FLIRT matrix and FNIRT warp (T1 → MNI) |
| `<T1>_to_<template>_linear.nii.gz` / `_nonlinear.nii.gz` | T1 registered to MNI, to check registration quality |
| `<T1>_std2sub_<time>.txt` / `.csv` | Coordinates; region volumes and centroids |
| `<T1>_std2sub_regions/*_nonlinear.nii.gz` / `*_linear.nii.gz` | Region masks on the T1 grid (uint8) |

Voxel indices are 0-based, as in FSLeyes. Add 1 for MATLAB/SPM.

A detailed manual (in Chinese) is in [`std2sub_app/README.md`](std2sub_app/README.md).

## Method

1. `flirt -in T1 -ref MNI -omat T1_to_MNI.mat` (12 DOF)
2. `fnirt --in=T1 --ref=MNI --aff=T1_to_MNI.mat --cout=T1_to_MNI_warp` (default settings)
3. Points: `std2imgcoord -img T1 -std MNI -warp <warp>` (non-linear) and `-xfm <mat>` (linear), with `-mm` and `-vox`.
4. Regions: the atlas voxel centres in the region's bounding box are mapped to T1 with one fast `std2imgcoord -vox` call. Each T1 voxel is then pulled back into MNI by inverting the trilinear map inside its atlas cell and is kept if its nearest atlas voxel belongs to the region. This is the same pull as `applywarp --interp=nn` with an inverse warp, without the slow `invwarp` step. Even large cortical regions take a few seconds.

## Repository layout

```
std2sub_app/          macOS app (SwiftUI) and build script
  src/main.swift          interface and conversion workflow
  src/viewer.swift        orthogonal slice viewer, atlas lookup and overlays
  src/region.swift        whole-region conversion (MNI → T1 mask)
  src/registration.swift  detecting and checking existing registrations
  src/nifti.swift         NIfTI-1 reader
  src/l10n.swift          Chinese / English
  atlases/                AAL and Schaefer 400 label maps (Harvard-Oxford is generated at build time)
  tools/prepare_atlases.py
  build.sh
std2sub/              original Python / tkinter script (needs a local FSL)
docs/                 screenshots and icon
```

## Licences

- **std2sub** (this repository's code): © 2026 Dr.fufuko, released under the [MIT licence](LICENSE). The MIT licence does not extend to the third-party components below (see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).
- **FSL** (FMRIB, University of Oxford): the built app bundles FSL 6.0 executables and the MNI152 templates under the [FSL licence](https://fsl.fmrib.ox.ac.uk/fsl/docs/license.html). That licence covers **non-commercial use only**, and its redistribution conditions include passing on FSL's source code. That is why this repository contains no FSL binaries or data, and why you build the app from your own FSL install.
- **Atlases**: AAL (Tzourio-Mazoyer et al., *NeuroImage* 2002), taken from MRIcron; Schaefer 2018, 400 parcels, 7 networks (Schaefer et al., *Cerebral Cortex* 2018; MIT licence, CBIG); Harvard-Oxford (distributed with FSL, generated locally at build time).
- If you use this tool in a publication, please cite FSL: Jenkinson et al., *NeuroImage* 2012; FLIRT: Jenkinson & Smith, *Med Image Anal* 2001; FNIRT: Andersson, Jenkinson & Smith, FMRIB TR07JA2, 2007.

---

## 中文说明

![std2sub 中文界面](docs/screenshot_zh.jpg)

**std2sub** 是一个离线的 macOS 小程序，用 FSL 的 FLIRT + FNIRT，把 **MNI 标准空间的坐标**（或 atlas 中的**整个脑区**）转换到**被试个体 T1 空间**。适用于 TMS / TUS 靶点定位、神经导航、ROI 分析等。

### 主要功能

- **坐标点**：一次输入一个或多个 MNI 坐标（`名称 R A S`），得到被试空间的 **RAS（mm）** 和 **体素（i, j, k）** 坐标，同时给出**非线性（FNIRT）**和**线性（FLIRT）**两种结果。
- **整块脑区**：从 **AAL**、**Harvard-Oxford**（皮层 / 皮层下）、**Schaefer 400（7 网络）** 中选择脑区，整块转换到 T1，保存为**与 T1 同网格的 mask**（`.nii.gz`），并给出体积和质心。
- **转换前确认输入**：MNI 三视图用十字线和小球标出坐标点、用琥珀色轮廓标出脑区，并列出它在四个 atlas 中的归属。
- **直观查看结果**：MNI 与 T1 同屏对照；开启联动光标后，在任一侧点击，另一侧会跳到对应位置。
- **配准只做一次**：FLIRT 矩阵和 FNIRT 形变场保存在 T1 旁边，之后自动复用。能自动识别文件夹中已有的配准（依据 FNIRT 日志或形变场文件头），也可以手动指定 `.mat` + 形变场。反向形变场（invwarp）或配错的文件会给出提示。
- **中文 / English** 界面，支持深色模式。
- **自带所需组件**：构建出的 app 内置 flirt、fnirt、std2imgcoord、img2stdcoord、MNI152 模板和 atlas，使用者无需安装 FSL 或 Python。

坐标点的结果与手动运行 FSL 完全一致；脑区 mask 与 `applywarp --interp=nn` + `invwarp` 的结果对比，Dice 为 0.994–0.997。

### 构建

需要 Apple 芯片的 Mac（macOS 12+）、Xcode 命令行工具，以及本机安装的 FSL 6.0（仅构建时需要）：

```bash
git clone https://github.com/Dr-fufuko/std2sub.git
cd std2sub/std2sub_app
./build.sh
```

构建产物在 `dist/` 中。由于 FSL 许可证的再分发条款，本仓库不提供打包好的 DMG，也不包含 FSL 的可执行文件和数据。

### 许可

本仓库的 std2sub 代码以 [MIT 许可证](LICENSE) 发布。MIT 许可不适用于 FSL（仅限非商业用途）和各 atlas，它们各自遵循原有的许可条款。

详细使用说明见 [`std2sub_app/README.md`](std2sub_app/README.md)。最早的 Python 版本在 [`std2sub/`](std2sub/) 中（需要本机安装 FSL；MNI 模板可从 `$FSLDIR/data/standard/` 复制）。

### 作者

Dr.fufuko
