<p align="center"><img src="docs/icon.png" width="112" alt="std2sub icon"></p>

<h1 align="center">std2sub</h1>

<p align="center"><b>MNI coordinates → subject native space</b><br>
A small offline macOS app that converts MNI-space coordinates, or whole atlas regions, into an individual subject's T1 space using FSL FLIRT + FNIRT.</p>

<p align="center"><a href="#中文说明">中文说明</a></p>

---

![std2sub: an MNI point (M1 hand knob) and where it lands in a subject's T1](docs/screenshot_en.jpg)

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

## Screenshots

| | |
|---|---|
| ![Whole-region conversion: the left hippocampus (AAL) on the MNI template and on the subject T1](docs/screenshot_region.jpg) | ![Zoomed subject view: FNIRT (red) and FLIRT (blue) results at the M1 hand knob](docs/screenshot_zoom.jpg) |
| **Whole-region conversion**: AAL left hippocampus in MNI (top) and on the subject T1 (bottom), with volume and centroid from both methods | **Zoom**: scroll or pinch over a slice to zoom around the mouse; the FNIRT (red) and FLIRT (blue) results differ by 1.4 mm here |
| ![Checking an input point against four atlases, with the Schaefer 400 overlay](docs/screenshot_atlas.jpg) | ![Chinese interface](docs/screenshot_zh.jpg) |
| **Check the input**: each MNI point is labelled in AAL, Harvard-Oxford and Schaefer 400; any atlas can be overlaid | **中文界面**: switch language at the top left |

The screenshots use a synthetic demo subject (the MNI152 template tilted, rescaled and smoothly warped), not data from a real participant.

## Download

**[⬇ Download the latest release](https://github.com/Dr-fufuko/std2sub/releases/latest)**: a `.dmg` or a `.zip`, same contents. Requires macOS 12 or later on Apple silicon (M1 or later). Nothing else to install: no FSL, no Python.

- **Install**: open the DMG and drag `std2sub` to Applications.
- **Or run without installing**: double-click `std2sub` inside the DMG, or unzip the `.zip` and double-click it.

The app is free and not notarised by Apple, so macOS blocks the first launch. Allow it once: double-click std2sub and click **Done**, then go to **System Settings → Privacy & Security** and click **Open Anyway** next to "std2sub was blocked". Or run:

```bash
xattr -dr com.apple.quarantine /Applications/std2sub.app
```

The download includes FSL's licence and the full source code of the bundled FSL parts (folder `Licenses and source`); see [Licences](#licences).

## Build from source

Needs Xcode Command Line Tools and a local [FSL](https://fsl.fmrib.ox.ac.uk/fsl/docs/) 6.0 install (only at build time).

```bash
git clone https://github.com/Dr-fufuko/std2sub.git
cd std2sub/std2sub_app
./build.sh                  # → dist/std2sub.app, plus a .dmg and a .zip to distribute
```

`build.sh` copies the FSL executables and every dynamic library they need from `$FSLDIR` (default `~/fsl`), fixes the library paths, compiles the SwiftUI app, generates the Harvard-Oxford atlas from your FSL install, and ad-hoc signs the result. It also downloads, from Oxford's GitLab, the source code of exactly the FSL packages it bundled, and adds it with all licence texts to the app, the DMG and the zip ([`tools/bundle_sources.py`](std2sub_app/tools/bundle_sources.py)).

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
  tools/bundle_sources.py  collects the bundled FSL parts' source code and licences
  packaging/               first-launch guide shipped in the DMG / zip
  build.sh
std2sub/              original Python / tkinter script (needs a local FSL)
docs/                 screenshots and icon
```

## Licences

- **std2sub** (this repository's code): © 2026 Dr.fufuko, released under the [MIT licence](LICENSE). The MIT licence does not extend to the third-party components below (see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).
- **FSL** (FMRIB, University of Oxford): the app bundles FSL 6.0 executables and libraries, the MNI152 templates and the Harvard-Oxford atlases under the [FSL licence](https://fsl.fmrib.ox.ac.uk/fsl/docs/license.html), **for non-commercial use only**. That licence allows passing FSL on without Oxford's separate permission when it is free of charge, its terms bind the recipient, and all source code is included. The released DMG and zip meet these conditions: they are free, ship `LICENCE.FSL`, and include the complete source code of every bundled FSL package (`Licenses and source/fsl-source`, listed in `SOURCES.md`). Anyone passing the app on must keep the package complete and must not charge for it. FSL binaries and data are not kept in this git repository.
- **Runtime libraries** bundled with FSL (OpenBLAS, libgfortran, libc++, OpenMP, zlib) keep their own open-source licences; their texts are in `Licenses and source/third-party`.
- **Atlases**: AAL (Tzourio-Mazoyer et al., *NeuroImage* 2002), taken from MRIcron; Schaefer 2018, 400 parcels, 7 networks (Schaefer et al., *Cerebral Cortex* 2018; MIT licence, CBIG); Harvard-Oxford (distributed with FSL, generated locally at build time).
- If you use this tool in a publication, please cite FSL: Jenkinson et al., *NeuroImage* 2012; FLIRT: Jenkinson & Smith, *Med Image Anal* 2001; FNIRT: Andersson, Jenkinson & Smith, FMRIB TR07JA2, 2007.

---

## 中文说明

![std2sub 中文界面：MNI 坐标点（M1 手区）及其在被试 T1 上的位置](docs/screenshot_zh.jpg)

**std2sub** 是一个离线的 macOS 小程序，用 FSL 的 FLIRT + FNIRT，把 **MNI 标准空间的坐标**（或 atlas 中的**整个脑区**）转换到**被试个体 T1 空间**。适用于 TMS / TUS 靶点定位、神经导航、ROI 分析等。

### 截图

| | |
|---|---|
| ![脑区整块转换](docs/screenshot_region.jpg) | ![放大查看](docs/screenshot_zoom.jpg) |
| **整块脑区转换**：AAL 左侧海马在 MNI（上）和被试 T1（下）上的位置，并给出两种方法的体积和质心 | **缩放**：在图像上滚动滚轮或双指捏合，以鼠标位置为中心放大；红色为 FNIRT、蓝色为 FLIRT 结果 |

截图中的“被试”是由 MNI152 模板倾斜、缩放并平滑形变得到的演示图像，不是真实被试的数据。

### 主要功能

- **坐标点**：一次输入一个或多个 MNI 坐标（`名称 R A S`），得到被试空间的 **RAS（mm）** 和 **体素（i, j, k）** 坐标，同时给出**非线性（FNIRT）**和**线性（FLIRT）**两种结果。
- **整块脑区**：从 **AAL**、**Harvard-Oxford**（皮层 / 皮层下）、**Schaefer 400（7 网络）** 中选择脑区，整块转换到 T1，保存为**与 T1 同网格的 mask**（`.nii.gz`），并给出体积和质心。
- **转换前确认输入**：MNI 三视图用十字线和小球标出坐标点、用琥珀色轮廓标出脑区，并列出它在四个 atlas 中的归属。
- **直观查看结果**：MNI 与 T1 同屏对照；开启联动光标后，在任一侧点击，另一侧会跳到对应位置。
- **配准只做一次**：FLIRT 矩阵和 FNIRT 形变场保存在 T1 旁边，之后自动复用。能自动识别文件夹中已有的配准（依据 FNIRT 日志或形变场文件头），也可以手动指定 `.mat` + 形变场。反向形变场（invwarp）或配错的文件会给出提示。
- **中文 / English** 界面，支持深色模式。
- **自带所需组件**：app 内置 flirt、fnirt、std2imgcoord、img2stdcoord、MNI152 模板和 atlas，使用者无需安装 FSL 或 Python。

坐标点的结果与手动运行 FSL 完全一致；脑区 mask 与 `applywarp --interp=nn` + `invwarp` 的结果对比，Dice 为 0.994–0.997。

### 下载使用

**[⬇ 下载最新版](https://github.com/Dr-fufuko/std2sub/releases/latest)**（`.dmg` 和 `.zip` 二选一，内容相同）。需要 Apple 芯片的 Mac（M1 及以后，macOS 12+），不需要另外安装 FSL、Python 或其他任何软件。

- **安装**：打开 DMG，把 std2sub 拖进“应用程序”。
- **免安装**：直接双击 DMG 里的 std2sub；或解压 zip 后双击。

本软件免费、没有经过苹果公证，所以第一次打开会被 macOS 拦住，只需放行一次：双击 std2sub，点“完成”，然后打开“系统设置 → 隐私与安全性”，在“已阻止 std2sub”旁点“仍要打开”。也可以在终端运行 `xattr -dr com.apple.quarantine /Applications/std2sub.app`。

### 从源码构建

需要 Apple 芯片的 Mac（macOS 12+）、Xcode 命令行工具，以及本机安装的 FSL 6.0（仅构建时需要）：

```bash
git clone https://github.com/Dr-fufuko/std2sub.git
cd std2sub/std2sub_app
./build.sh
```

构建产物（app、DMG、zip）在 `dist/` 中。构建时会从牛津官方 GitLab 下载所打包 FSL 组件对应版本的完整源码，连同各许可证一起放进安装包。

### 许可

- 本仓库的 std2sub 代码以 [MIT 许可证](LICENSE) 发布。MIT 许可不适用于 FSL 和各 atlas，它们各自遵循原有的许可条款。
- 内置的 FSL 部分按 FSL 许可证随附，**仅限非商业用途**。该许可证允许在以下条件下再分发，无需另行获得牛津大学许可：免费、接收者同样受该许可证约束、附上全部源代码。发布的 DMG 和 zip 满足这些条件：免费、附带 `LICENCE.FSL`，并在 `Licenses and source/fsl-source` 中附上所打包的每个 FSL 组件的完整源码。再转发时请保持安装包完整，且不得收费。

详细使用说明见 [`std2sub_app/README.md`](std2sub_app/README.md)。最早的 Python 版本在 [`std2sub/`](std2sub/) 中（需要本机安装 FSL；MNI 模板可从 `$FSLDIR/data/standard/` 复制）。

### 作者

Dr.fufuko
