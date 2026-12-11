#!/usr/bin/env python3
"""把 AAL / Harvard-Oxford / Schaefer400 整理成统一格式，写到 ../atlases/：
   <id>.nii.gz   整数标签图（保留原始仿射矩阵）
   <id>.txt      每行 "数值<TAB>名称"
只在更新 atlas 时运行一次；生成的文件随工程一起保存。依赖 nibabel、numpy。
用法: python3 prepare_atlases.py            生成全部 atlas（可用环境变量覆盖源文件路径）
      python3 prepare_atlases.py --only ho  只从 $FSLDIR 生成 Harvard-Oxford（build.sh 在缺少时自动调用；
                                           Harvard-Oxford 属于 FSL 数据，不放进 git 仓库）
"""
import os
import re
import sys
import xml.etree.ElementTree as ET

import nibabel as nib
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.environ.get("ATLAS_OUT", os.path.join(HERE, "..", "atlases"))
FSLDIR = os.environ.get("FSLDIR", os.path.expanduser("~/fsl"))

SRC = {
    "aal_img": os.environ.get("AAL_IMG", "/Applications/MRIcron.app/Contents/Resources/templates/aal.nii.gz"),
    "aal_txt": os.environ.get("AAL_TXT", "/Applications/MRIcron.app/Contents/Resources/templates/aal.nii.txt"),
    "ho_dir": os.path.join(FSLDIR, "data", "atlases"),
    # Schaefer2018_400Parcels_7Networks_order_FSLMNI152_1mm（此处取自 CONN 工具箱的原始文件）
    "sch_img": os.environ.get("SCHAEFER_IMG", os.path.expanduser("~/Desktop/Toolbox/conn25b/utils/otherrois/Schaefer2018.nii")),
    "sch_txt": os.environ.get("SCHAEFER_TXT", os.path.expanduser("~/Desktop/Toolbox/conn25b/utils/otherrois/Schaefer2018.txt")),
}


def save(atlas_id, img_path, labels):
    img = nib.load(img_path)
    data = np.rint(np.asanyarray(img.dataobj)).astype(np.int32)
    if data.ndim > 3:
        data = data[..., 0]
    present = set(np.unique(data).tolist()) - {0}
    missing = sorted(present - set(labels))
    if missing:
        raise SystemExit(f"{atlas_id}: 图像里有未命名的标签值 {missing[:10]}")
    dtype = np.uint8 if max(present) < 256 else np.uint16
    out = nib.Nifti1Image(data.astype(dtype), img.affine)
    out.header.set_sform(img.affine, code=4)
    out.header.set_qform(img.affine, code=4)
    nib.save(out, os.path.join(OUT, f"{atlas_id}.nii.gz"))
    with open(os.path.join(OUT, f"{atlas_id}.txt"), "w", encoding="utf-8") as f:
        for v in sorted(labels):
            f.write(f"{v}\t{labels[v]}\n")
    print(f"{atlas_id}: {img.shape}, {len(present)} 个脑区")


def fsl_xml_labels(xml_path):
    # FSL maxprob 图像中的值 = XML 里的 index + 1
    root = ET.parse(xml_path).getroot()
    return {int(l.get("index")) + 1: l.text.strip() for l in root.iter("label")}


def harvard_oxford():
    # Harvard-Oxford 皮层 / 皮层下（maxprob, 阈值 25%, 1mm）
    ho = SRC["ho_dir"]
    save("ho_cort", os.path.join(ho, "HarvardOxford", "HarvardOxford-cort-maxprob-thr25-1mm.nii.gz"),
         fsl_xml_labels(os.path.join(ho, "HarvardOxford-Cortical.xml")))
    save("ho_sub", os.path.join(ho, "HarvardOxford", "HarvardOxford-sub-maxprob-thr25-1mm.nii.gz"),
         fsl_xml_labels(os.path.join(ho, "HarvardOxford-Subcortical.xml")))


def main():
    os.makedirs(OUT, exist_ok=True)
    if sys.argv[1:] == ["--only", "ho"]:
        harvard_oxford()
        return

    # AAL (116 区)
    aal = {}
    for line in open(SRC["aal_txt"], encoding="utf-8"):
        parts = line.split()
        if len(parts) >= 2 and parts[0].isdigit():
            aal[int(parts[0])] = parts[1]
    save("aal", SRC["aal_img"], aal)

    harvard_oxford()

    # Schaefer 400, 7 networks。CONN 的标签形如 "LH.Vis.1 (pTFusC l -32 -41 -21)"，还原为官方命名
    sch = {}
    for i, line in enumerate(open(SRC["sch_txt"], encoding="utf-8").read().splitlines(), start=1):
        name = re.sub(r"\s*\(.*\)\s*$", "", line).strip()
        sch[i] = "7Networks_" + name.replace(".", "_")
    save("schaefer400", SRC["sch_img"], sch)


if __name__ == "__main__":
    main()
