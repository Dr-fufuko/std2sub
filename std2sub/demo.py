import os
import subprocess
import nibabel as nib
import numpy as np
from tkinter import Tk, filedialog, simpledialog, messagebox

def run_command(command):
    """
    运行系统命令并返回结果
    """
    try:
        result = subprocess.run(command, shell=True, check=True, text=True, capture_output=True)
        return result.stdout.strip()
    except subprocess.CalledProcessError as e:
        print(f"Error running command: {command}")
        print(e.stderr)
        raise

def generate_linear_transform(input_image, reference_image, transform_matrix):
    """
    使用 FSL 的 FLIRT 工具生成线性变换矩阵
    """
    if not os.path.exists(transform_matrix):
        command = f"flirt -in {input_image} -ref {reference_image} -omat {transform_matrix} -out {os.path.join(os.path.dirname(transform_matrix), 'linear_output.nii.gz')}"
        print("Running linear transformation (FLIRT)...")
        run_command(command)
        print(f"Linear transformation matrix saved to {transform_matrix}.")
    else:
        print(f"Linear transformation matrix already exists: {transform_matrix}.")

def generate_nonlinear_warp(input_image, reference_image, transform_matrix, warp_field):
    """
    使用 FSL 的 FNIRT 工具生成非线性变换形变场
    """
    if not os.path.exists(warp_field):
        command = (
            f"fnirt --in={input_image} --ref={reference_image} --aff={transform_matrix} "
            f"--cout={warp_field} --iout={os.path.join(os.path.dirname(warp_field), 'nonlinear_output.nii.gz')}"
        )
        print("Running nonlinear transformation (FNIRT)...")
        run_command(command)
        print(f"Nonlinear warp field saved to {warp_field}.")
    else:
        print(f"Nonlinear warp field already exists: {warp_field}.")

def compute_linear_coordinates(input_image, reference_image, std_coords, transform_matrix):
    """
    使用 FSL 的 std2imgcoord 工具计算线性变换后的坐标
    """
    std_x, std_y, std_z = std_coords
    linear_command = (
        f"echo {std_x} {std_y} {std_z} | "
        f"std2imgcoord -img {input_image} -std {reference_image} -xfm {transform_matrix} -mm"
    )
    linear_result = run_command(linear_command)
    return list(map(float, linear_result.split()))

def compute_nonlinear_coordinates(input_image, reference_image, std_coords, warp_field):
    """
    使用 FSL 的 std2imgcoord 工具计算非线性变换后的坐标
    """
    std_x, std_y, std_z = std_coords
    nonlinear_command = (
        f"echo {std_x} {std_y} {std_z} | "
        f"std2imgcoord -img {input_image} -std {reference_image} -warp {warp_field} -mm"
    )
    nonlinear_result = run_command(nonlinear_command)
    return list(map(float, nonlinear_result.split()))

def extract_qto_xyz(nifti_file_path):
    """
    提取 NIFTI 文件中的仿射矩阵
    """
    nifti_img = nib.load(nifti_file_path)
    affine_matrix = nifti_img.affine
    return affine_matrix[:4, :]

def compute_coordinates(M, RAS):
    """
    使用仿射矩阵计算 RAS 坐标到原始空间的转换
    """
    if len(RAS) != 3:
        raise ValueError("RAS must be a list or array with 3 elements (R, A, S).")
    RAS_homogeneous = np.append(RAS, 1)  # [R, A, S, 1]
    M_inv = np.linalg.inv(M)
    return np.dot(M_inv, RAS_homogeneous)

def save_results_to_txt(file_path, std_coords, linear_RAS, linear_d, nonlinear_RAS, nonlinear_d):
    """
    将结果保存到文本文件
    """
    with open(file_path, "w") as file:
        file.write("Standard Space Coordinates (Input):\n")
        file.write(f"{std_coords}\n\n")
        file.write("Linear Transformation Result (RAS):\n")
        file.write(f"{linear_RAS}\n\n")
        file.write("Linear Transformed Coordinates (d):\n")
        file.write(f"{linear_d}\n\n")
        file.write("Nonlinear Transformation Result (RAS):\n")
        file.write(f"{nonlinear_RAS}\n\n")
        file.write("Nonlinear Transformed Coordinates (d):\n")
        file.write(f"{nonlinear_d}\n")
    print(f"Results saved to {file_path}")

def get_user_input():
    """
    图形化输入：选择 NIFTI 文件和参考模板文件，输入 RAS 坐标
    """
    root = Tk()
    root.withdraw()  # 隐藏主窗口

    # 获取当前工作目录
    current_dir = os.getcwd()

    # 文件选择对话框 - 选择 NIFTI 文件
    nii_file = filedialog.askopenfilename(
        title="Select Subject‘s  NIFTI File",
        filetypes=[("All Files", "*.*")],
        initialdir=current_dir  # 设置默认路径为当前文件夹
    )
    if not nii_file:
        messagebox.showerror("Error", "No NIFTI file selected. Exiting.")
        exit()

    # 文件选择对话框 - 选择参考模板
    reference_image = filedialog.askopenfilename(
        title="Select Reference Template",
        filetypes=[("All Files", "*.*")],
        initialdir=current_dir  # 设置默认路径为当前文件夹
    )
    if not reference_image:
        messagebox.showerror("Error", "No Reference Template selected. Exiting.")
        exit()

    # 获取 RAS 坐标
    ras_x = simpledialog.askfloat("Input RAS Coordinates", "Enter R coordinate:")
    ras_y = simpledialog.askfloat("Input RAS Coordinates", "Enter A coordinate:")
    ras_z = simpledialog.askfloat("Input RAS Coordinates", "Enter S coordinate:")
    if None in (ras_x, ras_y, ras_z):
        messagebox.showerror("Error", "Incomplete RAS coordinates entered. Exiting.")
        exit()

    return nii_file, reference_image, [ras_x, ras_y, ras_z]

def get_output_file():
    """
    打开保存文件对话框，允许用户自定义文件名
    """
    root = Tk()
    root.withdraw()  # 隐藏主窗口

    save_file_path = filedialog.asksaveasfilename(
        title="Save Results As",
        defaultextension=".txt",  # 默认扩展名为 .txt
        filetypes=[("Text Files", "*.txt"), ("All Files", "*.*")],
        initialdir=os.path.dirname(nifti_file_path),  # 默认路径为Nii文件路径
        initialfile="transformation_results.txt"  # 默认文件名
    )

    if not save_file_path:
        print("No file selected for saving.")
        return None
    return save_file_path

# 主逻辑
if __name__ == "__main__":
    nifti_file_path, reference_image, std_coords = get_user_input()
    working_dir = os.path.dirname(nifti_file_path)  # 设置工作路径为 NIFTI 文件所在路径

    transform_matrix = os.path.join(working_dir, "transform.mat")
    warp_field = os.path.join(working_dir, "highres2standard_warp.nii.gz")

    # 生成线性变换矩阵
    generate_linear_transform(nifti_file_path, reference_image, transform_matrix)

    # 生成非线性形变场
    generate_nonlinear_warp(nifti_file_path, reference_image, transform_matrix, warp_field)
    # 新增：生成反向warp场
    invwarp_field = os.path.join(working_dir, "standard2highres_invwarp.nii.gz")  # 给反向warp起个名字
    invwarp_command = (
    f"invwarp -w {warp_field} -r {nifti_file_path} -o {invwarp_field}"
    )
    print("Running inverse warp (invwarp)...")
    run_command(invwarp_command)
    print(f"Inverse warp field saved to {invwarp_field}.")
    
    # 提取 NIFTI 的仿射矩阵
    M = extract_qto_xyz(nifti_file_path)

    # 计算线性变换的 RAS 坐标和最终结果
    linear_RAS = compute_linear_coordinates(nifti_file_path, reference_image, std_coords, transform_matrix)
    linear_d = compute_coordinates(M, linear_RAS)

    # 计算非线性变换的 RAS 坐标和最终结果
    nonlinear_RAS = compute_nonlinear_coordinates(nifti_file_path, reference_image, std_coords, invwarp_field)
    nonlinear_d = compute_coordinates(M, nonlinear_RAS)

    # 获取用户定义的保存路径
    output_file = get_output_file()
    if output_file:
        save_results_to_txt(output_file, std_coords, linear_RAS, linear_d, nonlinear_RAS, nonlinear_d)
        messagebox.showinfo("Success", f"Results saved to {output_file}")
    else:
        print("Save operation canceled.")

