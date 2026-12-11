## This tool is made by Guanfu Wu.

## This tool is for converting MNI space RAS coordinates into subject specific RAS coordinates and voxel coordinates.

## What you need:

	·FSL;
	·Nibabel;
	·Numpy;
	·subject's nii/nii.gz file.


## Use "python std2sub.py" to run this tool;

	1. Select subject's nii/nii.gz file;

	2. Select MNI reference nii/nii.gz file (provided in std2sub folder);
	   2.1 If your T1 image contains skull, use T1_1mm.nii.gz, if not, use 1mm_brain.nii.gz;

	3. Input RAS coordinates in MNI space (first R, than A, last S)

	4. Rename output files, which contains : input RAS coordinates, converted RAS
	   coordinates using flirt or fnirt, converted voxel coordinates accordingly.
	
	5. Remember to delete all intermediate files (affine matrix, warp, etc) if you need to 
	   calculate a new results (you find errors in former results)
## All outputs will be saved in the same folder as your subject's nii file.

## Enjoy!
