# container/

Build context of the FLUKA image. It holds only the Dockerfile and the entry script
`run_fluka.sh`. **FLUKA itself is not included** and must not be committed or redistributed.

## Get FLUKA

1. Register at <https://fluka.cern> and accept the FLUKA licence
   (<https://fluka.cern/about/licence>).
2. Download the Linux package for x86_64 built for the gfortran you will use (the sample was
   tested with `fluka_4-5.2.x86-Linux-gfor9_amd64.deb`, a Debian package), and any optional
   data package you need (for example a pointwise cross-section library).
3. Copy the `.deb` files into this directory. `.gitignore` excludes `*.deb`.
4. Run `scripts/build_and_push.sh` from the repository root.

## Rules that follow from the licence

- Push the image to a **private** ECR repository only (the stack's repository is private).
- Do not publish the image, the `.deb` files or the compiled `exFluka` binaries.
- Keep FLUKA copyright notices in any FLUKA input or user-routine files you share.

## What the image contains

Ubuntu 24.04, gfortran, AWS CLI v2 (pinned), FLUKA in `/usr/local/fluka`, a non-root user
`fluka`, and `run_fluka.sh` as entry point. The build fails if `rfluka`, `fff`, `lfluka`,
`ldpmqmd` or the `data/` directory is missing.
