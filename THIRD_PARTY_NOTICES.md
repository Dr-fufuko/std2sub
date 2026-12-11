# Third-party notices

The MIT licence in [LICENSE](LICENSE) covers the std2sub source code in this repository. It does not
cover third-party components, which keep their own terms:

- FSL (FMRIB, University of Oxford) is not included in this repository. The
  app built by build.sh bundles FSL executables, libraries and the MNI152
  templates from the builder's own FSL installation; those remain under the
  FSL licence (non-commercial use only). As that licence requires for
  redistribution, build.sh adds the complete source code of every bundled FSL
  package to the app, DMG and zip (folder "Licenses and source", see
  SOURCES.md there).
- Runtime libraries bundled with FSL (OpenBLAS, libgfortran, libc++,
  LLVM OpenMP, zlib) come unmodified from conda-forge under their own
  open-source licences; their licence texts are shipped in
  "Licenses and source/third-party".
- std2sub_app/atlases/aal.*: AAL atlas (Tzourio-Mazoyer et al., 2002), as
  distributed with MRIcron.
- std2sub_app/atlases/schaefer400.*: Schaefer 2018 parcellation, MIT licence
  (Computational Brain Imaging Group, CBIG).
- Harvard-Oxford atlases are generated at build time from FSL and remain under
  the FSL licence.
