# std2sub — MNI 坐标 → 被试个体空间坐标

作者：Dr.fufuko

把 **MNI 标准空间的 RAS 坐标（mm）** 转换为 **被试个体空间的 RAS 坐标（mm）和体素坐标（i, j, k）**，
同时给出线性（FLIRT）和非线性（FNIRT）两种结果。也可以从 atlas 中选一个**整块脑区**，转换成被试 T1 空间的 mask。

本程序已内置所需的 FSL 组件（flirt、fnirt、std2imgcoord、img2stdcoord）和 MNI152 1mm 模板，
**不需要安装 FSL、Python 或任何其他软件**，双击即可使用，全程离线。

## 系统要求

- macOS 12 或更高版本
- Apple 芯片（M1/M2/M3/M4…）的 Mac。Intel Mac 暂不支持。

## 安装

安装包从 <https://github.com/Dr-fufuko/std2sub/releases/latest> 下载，`.dmg` 和 `.zip` 内容相同，二选一。

1. **安装**：打开 `std2sub-x.y.z-macOS-arm64.dmg`，把 **std2sub** 拖进 **Applications（应用程序）**。
   **免安装**：也可以直接双击 DMG 里的 std2sub，或解压 zip 后双击运行。
2. **第一次打开**：本程序没有 Apple 开发者签名，macOS 会提示“无法验证开发者”或“未打开”。处理方法（任选一种）：
   - 先双击一次，在提示里点“完成”，然后去 **系统设置 → 隐私与安全性**，在“安全性”一栏点 **“仍要打开”**；或
   - 较早的 macOS：**按住 Control 点 std2sub → 打开 → 打开**；或
   - 在“终端”里运行：
     ```bash
     xattr -dr com.apple.quarantine /Applications/std2sub.app
     ```
   之后就可以正常双击打开了。

## 使用

界面支持 **中文 / English**，在窗口左上角切换（默认跟随系统语言，选择会被记住）。

1. **被试 T1 图像**：把 `.nii` / `.nii.gz` 拖进窗口，或点「选择…」。
2. **MNI 模板**：
   - T1 **已去颅骨** → 选 `MNI152_T1_1mm_brain`（默认）
   - T1 **含颅骨** → 选 `MNI152_T1_1mm`
   - 也可以选自定义模板。
3. **配准**：
   - **自动**（默认）：按以下顺序决定，不需要手动操作：
     1. 本程序之前保存的配准（`<T1名>_to_<模板名>.mat` / `_warp.nii.gz`）→ 直接复用；
     2. 否则 **自动识别 T1 文件夹里已有的配准**（例如旧版 `std2sub.py` 生成的 `transform.mat` + `highres2standard_warp.nii.gz`，或自己用 FSL 算的），识别到就直接使用，并在界面上写明依据；
     3. 都没有才运行 FLIRT + FNIRT（通常 10–25 分钟），结果保存后下次自动复用。
   - **使用已有的配准文件**：切换到这一项时，程序会把文件夹里识别到的配准 **自动填入**，并在「文件夹中识别到的配准」菜单里列出所有候选，也可以用「选择…」手动指定仿射矩阵（`flirt -omat`）和形变场（`fnirt --cout`）。程序会检查并提示常见错误：
     矩阵与形变场不是同一次配准、形变场的参考空间与模板不一致、误选了 invwarp 反转后的形变场（MNI→T1）等。
   - 勾选 **重新计算配准** 会忽略以上所有已有配准，重新计算。

   **自动识别的判断方法**：FNIRT 的形变场（`--cout`）文件头里记录了配准用的仿射矩阵和模板的网格，所以：
   - 有 FNIRT 日志时：日志中的 `--in` / `--ref` 必须正是当前 T1 和所选模板，否则不使用（例如同一文件夹里 T1_Brain → brain 模板的配准，不会被用到 T1 含颅骨图像上）；
   - 没有日志时：文件夹中某个 `.mat` 必须与形变场头文件里记录的矩阵完全一致，形变场的参考空间必须与模板一致，矩阵也要与该 T1 的图像几何吻合；
   - 如果找到多组都符合条件、又无法区分（例如没有日志、两张 T1 几何完全相同），程序不会猜，会列出候选让你手动选择。
4. **MNI 坐标**：每行一个点，格式为 `R A S` 或 `名称 R A S`，可一次输入多个点，例如
   ```
   AntHipp  -24 -12 -30
   PosHipp  -26 -32 -6
   -46 44 38
   ```
   输入后，右侧的 **MNI 标准脑** 视图会立即用十字线和红色小球标出该点，并列出它在
   **AAL、Harvard-Oxford（皮层 / 皮层下）、Schaefer 400** 中的脑区归属，方便确认坐标输入无误。
   输入多个点时，用右上角「显示」下拉菜单切换。

   **脑区（整块转换）**：点 **添加 atlas 脑区…**，从 AAL / Harvard-Oxford / Schaefer 400 中搜索并选择脑区
   （弹窗顶部会列出当前 MNI 光标处的脑区，可一键加入）。选中的脑区在 MNI 上以琥珀色高亮显示；
   转换后整块显示在 T1 上，并给出体积和质心坐标。可以只输入脑区、不输入坐标点。
5. 点 **开始转换**。第一次处理某个被试时需要做配准：FLIRT 约 1 分钟，**FNIRT 通常要 5–20 分钟**。
   同一被试 + 同一模板的配准结果会自动复用，之后再换坐标只需几秒钟。
   坐标框中有无法识别的行时会标出提示，改好或删掉后才能开始转换。
6. 结果以卡片形式显示在左侧：**红色高亮的是非线性（FNIRT）结果**（通常用这个），下面是线性（FLIRT）结果作参考。
   每组坐标旁有复制按钮；点某张卡片，右侧视图就切换到这个点。结果标题栏可复制全部结果或在 Finder 中打开结果文件。
   结果同时保存到 T1 所在文件夹：
   - `<T1名>_std2sub_<时间>.txt`：可读文本
   - `<T1名>_std2sub_<时间>.csv`：表格，可用 Excel 打开
   - 有脑区时：`<T1名>_std2sub_regions/<atlas>_<编号>_<脑区>_nonlinear.nii.gz` 和 `_linear.nii.gz`，
     即 T1 空间的脑区 mask（uint8，与 T1 同一网格，可直接在 FSLeyes 中叠加）；体积和质心也写进 txt / csv。

### 图像浏览器

右上角可选两种布局：

- **同时显示 MNI + T1**（默认）：上排 MNI 标准脑，下排被试 T1，直接对比转换前后的位置。
  勾选 **联动光标** 后，在任一侧点击，另一侧的十字线会跳到对应位置（MNI→T1 用 `std2imgcoord`，T1→MNI 用 `img2stdcoord`，
  按「T1 十字线使用」选择非线性 FNIRT 或线性 FLIRT）。因此也可以在 T1 上点一个解剖位置，直接看到它对应的 MNI 坐标和脑区。
  联动需要已有配准（转换过一次，或指定了已有的配准文件）；每次点击约需 1 秒。
- **单独展示 MNI / T1**：一次只显示一个空间，图像更大；转换完成后自动切换到 T1。

通用操作：

- 三个切面：冠状、矢状、轴位。神经学显示习惯：屏幕右侧 = 被试右侧（R），矢状面前方（A）在左；图中有方向字母。
- **在切面上点击或拖动** 可以移动十字线，右下角实时显示光标处的坐标和各 atlas 脑区；点 ⌖ 按钮回到选中的点。
- 「叠加 atlas」可以把某个 atlas 以彩色半透明方式叠加在 MNI 标准脑上。
- 缩放：鼠标放在图像上滚动滚轮（或触控板双指捏合），以鼠标所指位置为中心放大 / 缩小，最大 6 倍；放大镜按钮则以光标为中心缩放。"同时显示"时 MNI 和 T1 各自缩放，各有一组放大镜按钮。
- T1 上：红球 = 非线性（FNIRT）结果，青色球 = 线性（FLIRT）结果，并显示两者的 RAS 和体素坐标；
  「T1 十字线使用」可在两者之间切换。T1 上不显示 atlas。
- 某个 atlas 中该点“未标记”时（例如位于白质或脑外），会给出 6 mm 内最近的脑区和距离。

### 生成的文件（都在 T1 所在文件夹）

| 文件 | 内容 |
|---|---|
| `<T1名>_to_<模板名>.mat` | FLIRT 仿射矩阵（T1 → MNI） |
| `<T1名>_to_<模板名>_warp.nii.gz` | FNIRT 形变场（T1 → MNI） |
| `<T1名>_to_<模板名>_linear.nii.gz` | 线性配准后的 T1（可用来检查配准质量） |
| `<T1名>_to_<模板名>_nonlinear.nii.gz` | 非线性配准后的 T1（可用来检查配准质量） |
| `<T1名>_to_<模板名>_fnirt.log` | FNIRT 日志 |
| `<T1名>_std2sub_<时间>.txt / .csv` | 坐标结果（含脑区的体积和质心） |
| `<T1名>_std2sub_regions/*.nii.gz` | 脑区在 T1 空间的 mask（非线性 / 线性） |

**建议**用 FSLeyes / MRIcroGL 等查看 `_linear` / `_nonlinear` 图像与 MNI 模板是否对齐。
如果配准明显不对（例如 T1 方向错误、含颅骨却选了 brain 模板），修正后勾选 **“重新计算配准”** 再运行。

### 结果说明

- **RAS (mm)**：被试图像的世界坐标（依据 NIfTI 的 sform/qform），可直接用于神经导航等软件。
- **体素 (i, j, k)**：被试图像中的体素下标，从 0 开始计数（与 FSLeyes 显示一致；MATLAB/SPM 习惯从 1 开始，需各加 1）。

## 方法

与原 `std2sub.py` 相同：

1. `flirt -in T1 -ref MNI -omat <mat>`（12 自由度仿射配准）
2. `fnirt --in=T1 --ref=MNI --aff=<mat> --cout=<warp>`（默认参数）
3. `std2imgcoord -img T1 -std MNI -xfm <mat>` / `-warp <warp>`，分别以 `-mm` 和 `-vox` 输出
   （使用已有配准文件时跳过 1、2 步）
4. 脑区：取脑区外接框内所有 atlas 体素中心，用 `std2imgcoord -vox` 一次算出它们在 T1 中的位置；
   对每个 T1 体素，在所在的 atlas 体素格内反解三线性插值得到它的 MNI 位置，再按最近邻判断是否属于该脑区
   （与 `applywarp --interp=nn` 配合 `invwarp` 反向形变场的原理相同，但不需要耗时的 invwarp）。
   与 FSL `applywarp` + `invwarp` 的结果对比，Dice 系数为 0.994–0.997（AAL、Harvard-Oxford、Schaefer）。

## 许可

- std2sub 程序本身：作者 Dr.fufuko，源代码以 MIT 许可证发布（见仓库根目录 `LICENSE`）。MIT 许可不适用于下面的第三方组件。
- 内置的 FSL 组件与 MNI152 模板来自 FSL 6.0（FMRIB, University of Oxford），
  **仅限非商业用途**，使用和再分发须遵守随附的 `LICENCE.FSL`。按该许可证的要求，安装包的
  `Licenses and source/fsl-source` 文件夹附有所打包的每个 FSL 组件的完整源码（清单见 `SOURCES.md`，
  App 内 `Contents/Resources/Licenses and source` 也有一份）。再转发时请保持安装包完整，且不得收费。
- FSL 依赖的运行库（OpenBLAS、libgfortran、libc++、OpenMP、zlib）遵循各自的开源许可证，
  许可证文本在 `Licenses and source/third-party`。
- 内置 atlas（用于显示脑区名称和脑区整块转换，不影响坐标点的计算）：
  - **AAL**（116 区）：Tzourio-Mazoyer N, et al. *NeuroImage* 2002;15:273-89。文件取自 MRIcron。
  - **Harvard-Oxford** 皮层 / 皮层下（maxprob, 阈值 25%, 1 mm）：随 FSL 发布，遵循 `LICENCE.FSL`。
  - **Schaefer 2018, 400 区, 7 网络**（FSL MNI152 1 mm 版）：Schaefer A, et al. *Cerebral Cortex* 2018;28:3095-114。MIT 许可（CBIG）。
- 如在论文中使用，请引用 FSL：Jenkinson M, et al. FSL. *NeuroImage* 2012;62:782-90；
  FLIRT：Jenkinson & Smith 2001, *Med Image Anal*；FNIRT：Andersson, Jenkinson & Smith 2007, FMRIB TR07JA2。

---

## 从源码构建（开发者）

需要 Xcode 命令行工具和本机安装的 FSL（仅构建时需要）：

```bash
./build.sh            # 产物在 dist/：std2sub.app、std2sub-<版本>-macOS-arm64.dmg 和 .zip
VERSION=1.5.0 ./build.sh
```

- `src/main.swift`：界面与计算流程（SwiftUI）
- `src/viewer.swift`：三视图浏览器、atlas 查询与叠加
- `src/nifti.swift`：NIfTI-1 读取（.nii / .nii.gz）
- `src/l10n.swift`：中英文界面切换
- `src/registration.swift`：自动识别 / 检查已有的配准文件
- `src/region.swift`：脑区整块转换（MNI → T1 mask）
- `atlases/`：整理好的 atlas（由 `tools/prepare_atlases.py` 生成）。Harvard-Oxford 属于 FSL 数据，
  不放在 git 仓库里，`build.sh` 会在缺少时自动从本机 `$FSLDIR` 生成
- `src/make_icon.swift`：生成图标
- `tools/bundle_sources.py`：按实际打包的 FSL 组件，从牛津官方 GitLab 下载对应版本的源码（缓存在
  `~/Library/Caches/std2sub-build`），并收集其他运行库的许可证，生成 `SOURCES.md`
- `packaging/`：随 DMG / zip 附带的首次打开说明
- `build.sh`：收集 FSL 可执行文件和所有依赖的动态库、修正库路径、附上源码与许可证、编译、签名、打 DMG 和 zip
