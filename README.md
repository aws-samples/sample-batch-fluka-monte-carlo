# From a single machine to a thousand cores: elastic parallel FLUKA Monte Carlo on AWS Batch

> **IMPORTANT DISCLAIMER**
>
> This is sample code for non-production use, for educational and demonstration purposes only.
> It is NOT intended for production use without additional security, performance, and reliability
> considerations.
> Work with your security and legal teams to meet your organizational security, regulatory,
> and compliance requirements before deployment.
>
> **Healthcare data:** this sample is not designed for patient data (PHI). If you use it for
> clinical dose calculation, you are responsible for the safeguards and compliance (for
> example HIPAA) that such data requires.

FLUKA is a particle-transport Monte Carlo code used for dose calculation, shielding and
accelerator design. Statistical accuracy grows with the number of simulated particles, so
accuracy turns into a demand for compute. This sample shows how to turn one FLUKA input into an
**AWS Batch array job**: every array child runs the same input with its own random seed in
its own container, writes its results to Amazon S3, and the children never talk to each other.
Compute comes from Spot instances that scale from zero and back to zero.

How far it scales: AWS Batch accepts array jobs of up to 10,000 children and `submit_job.sh` allows the
same. The tests of this sample ran 2 to 4 children at a time (see "What was tested, and what was not");
a run with a thousand cores or more was not repeated with this code.

## FLUKA licence - read this first

**FLUKA is not part of this repository.** It is licensed by CERN and INFN. You must register at
<https://fluka.cern>, accept the licence (<https://fluka.cern/about/licence>), and download the
Linux package yourself. The container image you build contains FLUKA: keep it in a **private**
registry, never publish it, and never publish the `.deb` files or compiled FLUKA executables.
This repository is licensed MIT-0, which covers only the files in it.

## What is inside

```text
infraforge/              InfraForge configuration template and the script that fills it in
scripts/deploy.sh        deploy with InfraForge (VPC, Batch, ECR, optional hosts), write .state/stack.env
scripts/build_and_push.sh build the image from your FLUKA .deb files, push to your private ECR
scripts/submit_job.sh    upload input files and submit an array job
scripts/download_results.sh, cancel_job.sh, cleanup.sh
container/               Dockerfile and run_fluka.sh (the entry script of every array child)
workstation/             optional: set up the Amazon DCV workstation (FLUKA, Flair, S3 mount, job scripts)
examples/                a small proton-in-water input and a minimal user routine
docs/                    threat model
tests/run_tests.sh       offline tests (no AWS account, no FLUKA, no Docker)
```

[InfraForge](https://github.com/awslabs/InfraForge) is an AWS open-source tool that turns a JSON
file into a CDK deployment. `infraforge/config.template.json` describes a VPC, a Spot compute
environment with its queue, and a job definition; `scripts/deploy.sh` fills in your values and runs
it.

How a job runs:

```mermaid
flowchart LR
  A[submit_job.sh] -->|input, *.f| B[(S3 fluka/jobs/NAME)]
  A -->|array job, N children| C[AWS Batch queue]
  C --> D[child 0: seed 1]
  C --> E[child 1: seed 2]
  C --> F[child N-1: seed N]
  B --> D
  B --> E
  B --> F
  D --> G[(S3 fluka/results/NAME)]
  E --> G
  F --> G
```

Each child: downloads the input, compiles and links any `*.f` user routines with FLUKA's
`fff` and `lfluka` (or `ldpmqmd` when a `qmd_*.f` file is present), sets the `RANDOMIZ` card to
seed = child index + 1, runs `rfluka`, and uploads the results. Child 0 also keeps the
linked `exFluka` and the object files under `fluka/jobs/NAME/` so a run can be traced back to
the exact executable. Merging the statistics of the children (`usbsuw`, `usxsuw`, Flair) is done
afterwards with FLUKA's own tools; this sample does not merge.

## Safety: what the scripts read, write and need

- `deploy.sh` installs the precompiled InfraForge into `.infraforge/` (the installer is downloaded
  from the public InfraForge distribution,
  <https://aws-hpc-builder.s3.amazonaws.com/project/apps/ifmanager.sh>, and run; it fetches the
  latest release, not a pinned one) unless you set `INFRAFORGE_DIR` to a build of your own (see
  "Which InfraForge to use"), runs `cdk bootstrap` when the Region
  has no `CDKToolkit` stack, and deploys one stack. It asks for confirmation, or needs `--yes`.
  `--dry-run` only checks your settings. It may create the account-wide EC2 Spot service-linked
  role once if it does not exist.
- **Use a Region where you have nothing deployed with InfraForge or CDK.** The script refuses the
  stack name `aws-infra-forge` (InfraForge's own default), names the queue, job definition and ECR
  repository after your stack name, and `cleanup.sh` deletes only that stack, that repository and a
  bucket it created itself. It never deletes `CDKToolkit`.
- The compute nodes have **no inbound rules** and sit in private subnets behind a NAT gateway. The
  job role has no managed policy at all: the template gives InfraForge an empty list, so the role
  exists but starts with no permissions (container logs reach CloudWatch Logs through the instance
  and execution roles, so it needs no logs access). `deploy.sh` then adds one inline policy that
  follows the data flow: **read** `fluka/jobs/`, **write** `fluka/results/` and the build products
  of child 0 (`fluka/jobs/<name>/exFluka` and `*.o`). A job, including a user Fortran routine, cannot
  write `fluka/packages/` or `fluka/tools/`, which the workstation installs and runs as root. Jobs
  that share the role can still change each other's inputs and results.
- The optional workstation has no inbound ports either; you reach it with Session Manager. Its role
  has one managed policy (`AmazonSSMManagedInstanceCore`) and one inline policy: submit to this
  stack's queue, read job status, stop jobs of the account's Batch queues (Batch does not let you
  narrow that by queue), read the logs of the log group `/aws/batch/job` only, read
  `fluka/packages/`, `fluka/tools/` and `fluka/results/`, and upload to `fluka/jobs/`.
- `cancel_job.sh` terminates nothing without `--yes`. `cleanup.sh` deletes only with `--yes` or a
  typed confirmation, and refuses while jobs are active. The bucket you name in `S3_BUCKET` is
  never deleted.
- Cost: a NAT gateway and any running instances are billed while they exist. Compute scales from 0
  up to `MAX_VCPUS` (default 256). Lower it to cap spend, and run `scripts/cleanup.sh` when done.
- FLUKA input and Fortran files are code. Anyone who can write to `s3://<bucket>/fluka/jobs/` can
  run code on the compute nodes. See [docs/threat-model.txt](docs/threat-model.txt).

## Requirements

- An AWS account and the AWS CLI v2, signed in with short-lived credentials (an IAM role, IAM
  Identity Center / SSO, or an instance profile; avoid long-lived access keys), with rights to
  create the resources above.
  Check your EC2 Spot vCPU quota before you raise `MAX_VCPUS`.
- Node.js and the AWS CDK CLI (`npm install -g aws-cdk`) on the machine that runs `deploy.sh`.
- Docker with `buildx` (the image is `linux/amd64`; on an ARM laptop the build is emulated and
  slow, so building on an x86_64 EC2 instance is the easier route), and `bash` 3.2 or newer.
- The FLUKA `.deb` packages from <https://fluka.cern> (see [container/README.md](container/README.md)).
- Tested with FLUKA 4.5.2 (`fluka_4-5.2.x86-Linux-gfor9_amd64.deb` plus the optional
  `fluka-pw-jeff-3.3` data package). Other versions are not tested.

## Which InfraForge to use: precompiled or your own build

`scripts/deploy.sh` needs the `infraforge` program. You have two ways to get it:

- **Precompiled release (default).** If `.infraforge/infraforge` does not exist, `deploy.sh` downloads
  InfraForge's installer and runs it. This is the quickest way, but it always fetches the latest
  release, not a pinned one, and the sample does not verify a checksum of what it downloads.
  Delete `.infraforge/` to fetch a newer release; an existing copy is not updated by itself.
- **Your own build from source.** Build InfraForge yourself, from a commit you have reviewed and
  pinned, then point the sample at it. This also avoids running a downloaded installer.

  ```bash
  git clone https://github.com/awslabs/InfraForge.git
  cd InfraForge
  git checkout <tag or commit you reviewed>
  bash scripts/build.sh        # needs Go 1.23 or later; writes cmd/infraforge/infraforge
  ```

  Then set the absolute path of the directory that holds the binary in `config.env`:

  ```bash
  INFRAFORGE_DIR=/home/me/InfraForge/cmd/infraforge
  ```

  `deploy.sh` uses the binary there as is (it refuses a directory without one, and never downloads
  into a directory you named). It writes the generated `config.json` into that directory, which is
  where InfraForge reads its configuration, and prints the InfraForge version it is using. If the
  Go module proxy is blocked on your network, `go mod download` fails with a timeout; setting
  `GOPROXY=direct` (fetch from GitHub) or your own proxy fixes that.

**Both routes have the same boot-time behaviour.** The instances that InfraForge creates run a
launcher (`userdata.sh`) at first boot. It downloads the module named in `userDataToken` from
`https://aws-hpc-builder.s3.amazonaws.com/project/apps/aws-auto-launch/userdata/<module>_template.sh`
and runs it as root. The launcher uses `curl ... -JLOk`, so TLS certificate checking is **off**, the
objects are not versioned, and nothing checks a checksum. This sample uses the module `nas` on the Batch
nodes (it installs a few packages and has no effect on the jobs) and `nicedcv` on the optional
workstation. The objects reviewed on 2026-12-15 had these SHA256 values: `nas_template.sh`
`a3c8df16b767c558a9468fb4974a6ee1ca81d6149e804022653d96c71ab65058`, `nicedcv_template.sh`
`55efe9e9474c3c59e86d2d79a31588fe5903b64ef0f742d62ea46ac44359b320`. The sample cannot turn the
download off: an empty `userDataToken` on the Batch instance is read as "use the default (`nas`)", and
an empty default removes the launch template of the compute environment, which also removes its
IMDSv2 requirement. If your policy does not allow this, review the modules, host them yourself and
point InfraForge to your copy (see the InfraForge documentation), or leave out the workstation.

The two routes can be different versions, and this matters for one bug: with InfraForge `4fbaa7c`
and an empty `keyName`, a second deploy over an existing stack could fail (see "Notes from testing").
It is fixed in InfraForge `71caefe` and later. Use `71caefe` or newer, and delete `.infraforge/`
if you installed the precompiled release before that.

Which versions were tried (2026-12-03, one run each):

- `4fbaa7c`, precompiled: all the deployment tests in this document (stack, image, jobs, workstation).
- `8ba21c0`, source build: `cdk synth` only, with this sample's configuration (Spot and GPU pools,
  workstation). It produced the same queue, compute environment and job definition names.
- `71caefe`, source build (the precompiled release was at the same version, but was not run because
  its download was too slow that day): `cdk synth` of the shipped configuration gave the same key
  pair resource as `4fbaa7c`; with an empty `keyName` the resource is now stable over repeated
  synthesis; and a stack with the workstation only, deployed with an empty `keyName`, was updated
  (subnet and security group changed) and then deployed again unchanged without the earlier error.
  The rest of this sample (jobs, image build) was not re-run on `71caefe`.

The `ami-lookup` helper that InfraForge's `scripts/build.sh` also builds was not needed for this
sample's configuration.

## Usage

```bash
cp config.env.example config.env        # set AWS_REGION at least; it has no default on purpose
scripts/deploy.sh --create-bucket       # about 5 minutes: VPC, Batch, ECR, a private bucket
cp ~/Downloads/fluka*.deb container/    # your own download; git ignores *.deb
scripts/build_and_push.sh               # builds linux/amd64, pushes to your private ECR

# 4 children, 1 rfluka cycle each, seeds 1..4
scripts/submit_job.sh -n water1 -i examples/proton_water.inp -a 4 -c 1

# with a user routine compiled in the container
scripts/submit_job.sh -n usr1 -i examples/user_routine/proton_water_usrini.inp -f examples/user_routine -a 2 -c 1

aws batch describe-jobs --jobs <job id> --query 'jobs[0].status' --output text
scripts/download_results.sh water1      # to ./results/water1
scripts/cleanup.sh                      # delete what deploy.sh created
```

Total primaries = array size x cycles x the number in the `START` card. Choose an array size
for the parallelism you want and the cycles for how long each child runs.

### `scripts/submit_job.sh` options

| Option | Meaning | Default |
|---|---|---|
| `-n JOBNAME` | name used in the S3 paths (letters, digits, `_`, `-`) | `fluka` |
| `-i FILE` | FLUKA input, must end in `.inp`; keeps its name in S3 | `./input.inp` |
| `-f DIR` | directory with `*.f` and data files (top level only) | directory of `-i` |
| `-a N` | array size 2-10000; `1` submits a single job | `1` |
| `-c N` | `rfluka` cycles per child | `5` |
| `-b BUCKET`, `-q QUEUE`, `-d JOBDEF` | override the values in `.state/stack.env` | from state |
| `-V`, `-G` | override vCPUs, memory (MiB) of the job definition | job definition |
| `-N` | dry run: show uploads and the submit call, change nothing | off |

### Settings (`config.env`)

`AWS_REGION` (required), `AWS_PROFILE`, `STACK_NAME`, `S3_BUCKET`, `IMAGE_TAG`, `INSTANCE_TYPES`,
`MAX_VCPUS`, `ENABLE_GPU_POOL`, `ENABLE_WORKSTATION` (both default to
`false`), `INFRAFORGE_DIR` (your own InfraForge build, see above). Unknown keys are
rejected; values from the environment win over the file.

## Optional parts

- `ENABLE_GPU_POOL=true` adds a `g4dn` compute environment and a second queue. FLUKA does not use
  GPUs; it is only here for workloads of yours that do, submitted with `-q <stack>-gpu-queue`.
- `ENABLE_WORKSTATION=true` adds an Amazon DCV (formerly NICE DCV) desktop (`c6i.2xlarge`, Ubuntu 24.04). Then follow the
  header of `workstation/init_workstation.sh`: upload the FLUKA (and Flair) packages and the job
  scripts to your bucket, run the script on the host through Session Manager, and connect with a
  port-forwarded browser session. Flair is not included; you download it yourself.
  **The DCV login is the password of the `ubuntu` user.** InfraForge's workstation module sets a
  fixed, publicly known password at first boot. `init_workstation.sh` replaces it: it asks you for a
  new one when you run it in a terminal, and otherwise locks the password (then run `sudo passwd
  ubuntu` before your first login). Until you have run the script, treat the password as public.
  Do not open port 8443 to a network; use Session Manager port forwarding.

## Results

Each child uploads to `s3://<bucket>/fluka/results/<JOBNAME>/`:

| File | Content |
|---|---|
| `<name>_<seed>001.out`, `.err`, `.log` | FLUKA output, error and run log of the child |
| `<name>_<seed>001_fort.<unit>` | scoring output (for example the `USRBIN` unit in the input) |

Merge the `*_fort.*` files of all children with FLUKA's `usbsuw` or `usxsuw`. Container logs go
to CloudWatch Logs, log group `/aws/batch/job` (the Batch default, shared by every Batch job in the Region).

## What was tested, and what was not

Tested on 2026-12-03 in one Region and one account (a Region with nothing else deployed), one run
each, with FLUKA 4.5.2:

- `deploy.sh --create-bucket` with InfraForge: stack creation in about 4 minutes (the first time
  including `cdk bootstrap`), then `cleanup.sh`, then `deploy.sh` again.
- Image build and push on an x86_64 EC2 instance, a 4-child array job on Spot (all succeeded, each
  child with its own seed and different scoring output), and a 2-child array job with a user
  routine compiled and linked in the container (the routine's output line appears in the FLUKA
  output). Results downloaded with `download_results.sh`. A job waits about two minutes for the
  first Spot instance; the example children run about ten seconds each. These are single
  observations, not benchmarks.
- With `ENABLE_WORKSTATION=true`: the host came up and registered with Session Manager.
  `init_workstation.sh` installed FLUKA from the packages in the bucket, the results prefix was
  mounted read-only and readable, and `submit_job.sh` and `cancel_job.sh` ran with the scoped role
  (a job was submitted and cancelled).
- In-place update with InfraForge `4fbaa7c`: a stack with the workstation, deployed with the
  generated fixed `keyName`, was updated by changing its subnet and security group (public to
  private). The update succeeded (the instance was replaced, as that change requires), where the
  same change with an empty `keyName` had failed. This was one test with the workstation only.
- The same update with an empty `keyName` on InfraForge `71caefe` also succeeded (see "Which
  InfraForge to use").
- 142 offline tests (`tests/run_tests.sh`, all passing) cover argument and config validation, the
  configuration generator, the seed logic, the check of the FLUKA installation, the compile and
  link branches, uploads and exclusions with a stub AWS CLI and a fake FLUKA tree.

Re-tested on 2026-12-15 after the changes of the security review (one Region, one account, nothing
else deployed there, InfraForge `7a80810` precompiled, one run each; the stack was deleted afterwards):

- `deploy.sh --create-bucket` with `ENABLE_WORKSTATION=true`: stack creation in about 4 minutes.
- Job role: with the real job role, in jobs of the stack's job queue, reading an input of
  `fluka/jobs/`, and writing `fluka/results/`, `fluka/jobs/<name>/exFluka` and `fluka/jobs/<name>/*.o`,
  succeeded. Writing another file under `fluka/jobs/`, writing `fluka/packages/` or `fluka/tools/`,
  writing outside `fluka/`, and reading `fluka/packages/` were all denied (AccessDenied or 403). The
  containers' logs appeared in the log group `/aws/batch/job` although the job role has no logs
  permission.
- Workstation (Ubuntu 24.04, `c6i.2xlarge`): after the first boot the `ubuntu` password was set
  (`passwd -S` showed `P`, the fixed InfraForge password). `init_workstation.sh`, run through Session
  Manager without a terminal, installed the FLUKA package, the AWS CLI 2.22.0 and Mountpoint 1.26.0 after
  a signature check, and left the password locked (`L`). A tampered download and a wrong fingerprint were
  refused; with `PACKAGE_SHA256SUMS` a wrong checksum stopped the script before it installed anything and
  the right one passed. The Amazon DCV session that the InfraForge module had created was found and
  kept; the results prefix was mounted read-only and readable.
- Workstation role: upload to `fluka/jobs/` and reading `fluka/packages/` and `fluka/results/`
  succeeded; writing `fluka/packages/`, `fluka/tools/` and `fluka/results/`, and reading `fluka/jobs/`,
  were denied. This run still had the managed policy `CloudWatchLogsReadOnlyAccess` on the
  workstation; it was replaced afterwards by the inline statement for the log group `/aws/batch/job`.
  The two policy documents (partitions `aws` and `aws-cn`) passed IAM Access Analyzer policy validation
  with no findings, and the offline tests check their statements, but the log statement was not
  exercised on a host.
- Image: built from the Dockerfile of this sample on an x86_64 instance with FLUKA 4.5.2 and
  scanned with Trivy; see the security review notes in [docs/threat-model.txt](docs/threat-model.txt).

Not tested: Regions other than the one above, **the China Regions**, the GPU pool (the compute environment and queue were
created; no GPU job was run), the Amazon DCV browser login and Flair, thousands of children,
`qmd_*.f` user routines with real physics code, Spot interruption recovery beyond Batch's retry.

## Regions

This sample was tested in one global Region only. The inline IAM policies of `deploy.sh` and the bucket
policy use the ARN partition computed from `AWS_REGION` (`aws`, `aws-cn` or `aws-us-gov`), so they
should match the resources in the China Regions, but that was **not tested**. Several things the
sample uses live on global endpoints: the InfraForge installer and the boot modules
(`aws-hpc-builder.s3.amazonaws.com`), `public.ecr.aws` (base image of the Dockerfile),
`awscli.amazonaws.com`, `s3.amazonaws.com` (Mountpoint) and the Amazon DCV download host that
InfraForge's workstation module uses. Whether private subnets in a China Region reach all of them
reliably was not verified. If a download fails, fix the network path; do not widen the IAM
policies to `"Resource": "*"` and do not replace the downloads with unofficial mirrors.

## Notes from testing

- Accounts that enable **VPC Block Public Access** (block-ingress) cannot use public subnets with
  public IPs for instances: they could not reach package mirrors, ECR or CloudWatch. This sample
  therefore puts every instance, the workstation included, in a private subnet behind a NAT gateway.
- With InfraForge `4fbaa7c` and an empty `keyName`, deploying a second time over an existing stack
  failed before any change was made ("AWS::EC2::KeyPair ... already exists"): the key pair's logical
  ID was derived from an unresolved token whose number differs between runs. The InfraForge
  developers fixed it in `71caefe`. `infraforge/make_config.py` still sets a fixed `keyName` (the
  stack name), so older InfraForge copies work too; on `71caefe` this gives the same key pair
  resource as before. A stack created by an older InfraForge with an empty `keyName` hits the error
  once on its first update after upgrading; run `cleanup.sh` and `deploy.sh` once instead.
- The workstation installs its desktop and DCV in the first minutes after launch (user data of
  InfraForge). In one test the DCV download failed while the desktop install was switching the
  network configuration; re-running `bash /var/lib/cloud/instance/scripts/part-001` as root on
  the host installed it. EC2 may show the instance status check as impaired afterwards while
  Session Manager still works. `init_workstation.sh` waits for cloud-init to finish first.
- The workstation's desktop login is the system password of the `ubuntu` user (see "Optional
  parts"). This sample did not verify a browser login to the desktop.
- InfraForge creates an `AWS::EC2::KeyPair` for the hosts (`make_config.py` sets its name to the
  stack name). CloudFormation stores the private key of such a key pair in Systems Manager
  Parameter Store (`/ec2/keypair/<key-pair-id>`), so anyone who may read that parameter gets an SSH
  key for the hosts. The hosts have no inbound port and are reached with Session Manager, so the key is
  not needed; do not allow `ssm:GetParameter` on `/ec2/keypair/*` to people who do not need it.
- The Dockerfile references the base image by tag and downloads the AWS CLI at a pinned version
  without checking its signature. In your own builds, pin the base image digest and verify the AWS
  CLI signature (see the AWS CLI installation guide).
- Spot capacity differs by instance family and Region; the default list is `c5` sizes. Widen
  `INSTANCE_TYPES` if jobs stay in `RUNNABLE`.
- `minvCpus` is 0 on purpose: with a higher value instances stay up (and billed) while idle.
- `submit_job.sh` uploads only the input file unless you pass `-f DIR`; with `-f`, every top-level
  file of that directory (except `*.inp`, `*.o`, editor backups, `*.flair`) goes to S3 and into the
  job. Point it at a directory that holds only what the job needs.

## Left out on purpose

The monitoring stack (dashboards, alarms, cost tracking) of the original project is not included;
it was never tested. An AI-assistant host (OpenClaw through InfraForge, with Amazon Bedrock) that an
earlier version of this sample could add is not included either: its InfraForge boot module fetches and
runs code that is not pinned, and Amazon Bedrock is not available in the China Regions.
`ENABLE_AI_ASSISTANT` in `config.env` or in the environment is rejected with a message that says so. Merging and plotting the results is done with FLUKA's own tools on a machine
where you have installed FLUKA and Flair, for example the workstation above.

## Clean-up

`scripts/cleanup.sh --yes` deletes the InfraForge stack (VPC, Batch resources, hosts, roles), the ECR
repository with its images, and the bucket when `deploy.sh --create-bucket` created it. It leaves
three things on purpose, in case other projects use them: the `CDKToolkit` stack and its
bucket from `cdk bootstrap`, the Batch default log group `/aws/batch/job`, and a bucket you
provided. If the VPC cannot be deleted at the first try (network interfaces are released a few
minutes after the instances end), the script waits and deletes again, up to three times. Check
afterwards with `aws cloudformation list-stacks --stack-status-filter DELETE_FAILED`.

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## License

This library is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file. FLUKA is not
included and has its own licence.
